// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IHANSVoting} from "./IHANSVoting.sol";
import {IHANSStakingV3Eligibility} from "./IHANSStakingV3.sol";

/**
 * @title IHANSMintable
 * @notice The two functions of the unchanged HANSToken the mint adapter relies on: the owner-only
 *         `mint(amount, memoHash)` (selector 0x1801fbe5; it mints to the token's live treasury)
 *         and `owner()` (the HANS TimelockController).
 */
interface IHANSMintable {
    function mint(uint256 amount, bytes32 memoHash) external;
    function owner() external view returns (address);
}

/**
 * @title IHANSMintQueue
 * @notice Full external interface of HANSMintQueue, the restricted mint adapter of the HANS
 *         governance pilot. Normative specification: docs/GOVERNANCE_V3_DESIGN.md §21.
 *
 *         It turns a passed MERGER_MINT proposal of one pinned HANSVoting into exactly one timelock
 *         operation, `HANS.mint(pkg.mintAmount, pkg.termsHash)` (target HANS, value 0, predecessor 0,
 *         a salt bound to the chain, this adapter, the voting contract and the proposal id), with a
 *         delay of at least its own permanent floor. It is HANS's own design (no MarketDAO code), and
 *         no audit covers it.
 *
 *         Summary (FINAL-PLAN decisions in brackets):
 *           - It holds the timelock's PROPOSER role only, granted by a timelocked grantRole: no
 *             CANCELLER, no EXECUTOR, no admin. No owner, no setter, no pause, no upgrade, nothing
 *             payable, no generic call. Its only timelock writes are one `schedule` call site (target
 *             fixed to HANS, value 0) and one `execute` call site.
 *           - `queue(id)` is permissionless [B11, P5]. It authenticates the proposal (the pinned
 *             voting, category MERGER_MINT, not cancelled, this chain), recomputes the result from the
 *             frozen tally with immutable floors (30% quorum, 51% approval, one full week of voting)
 *             AND requires voting.state(id) == Passed AND the proposal's E == staking.eligibleAt(B),
 *             then checks the queue window (7 days after the close, then Expired) [A7], the replay
 *             guard, that no other proposal holds the same termsHash with a Queued or Executed mint
 *             [A7], that the timelock owns HANS and that this adapter holds PROPOSER. It schedules
 *             with delay = max(timelock.getMinDelay(), minDelayFloor) (72 h mainnet, 600 s testnet)
 *             [A7], or adopts the identical operation if the Gov Safe already scheduled it with
 *             `operation(id)`. There is no per-proposal and no cumulative cap [A7].
 *           - `execute(id)` wraps the timelock's open `execute` [A6]; anyone may call either.
 *           - `operation(id)` returns the exact arguments (the Safe route uses them, so a Safe
 *             pre-schedule is the identical operation and is adopted, never duplicated).
 *           - `status(id)`: Upcoming / Voting / Failed / Cancelled (from voting); Passed (not queued,
 *             inside the window); Expired (not queued, after it; terminal); Queued / Ready / Executed
 *             (timelock Waiting / Ready / Done); Vetoed (queued, timelock Unset: cancelled; never
 *             re-queued, a new vote is needed).
 *           - No try/catch anywhere: a failed queue or execute reverts and changes nothing, so the
 *             proposal stays Passed (or the operation Ready) and can be retried.
 *           - The Gov Safe keeps its direct mint route and, with the guardian, its veto (handover
 *             §8.4). The adapter's floor and termsHash rule protect only its own route.
 */
interface IHANSMintQueue {
    // ---------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------

    /// @notice The mint pipeline state of a proposal (a pure function of the voting proposal, the
    ///         adapter's record, the timelock's operation state and the time).
    ///         Upcoming, Voting, Failed, Cancelled: voting's state, never queued.
    ///         Passed: voting says Passed, not queued, now < endTime + queueWindow.
    ///         Expired: voting says Passed, not queued, now >= endTime + queueWindow (terminal).
    ///         Queued / Ready / Executed: queued here; the timelock says Waiting / Ready / Done.
    ///         Vetoed: queued here; the timelock says Unset, i.e. the operation was cancelled
    ///         (terminal for the adapter: it never schedules a proposal twice).
    enum MintStatus {
        Upcoming,
        Voting,
        Failed,
        Cancelled,
        Passed,
        Expired,
        Queued,
        Ready,
        Executed,
        Vetoed
    }

    /// @notice What `queue` recorded for a proposal (all zero if never queued). A write-once record
    ///         of the moment of queueing, not the live state: while the status is Queued or Ready,
    ///         the live ready time (the end of the veto window) is
    ///         `timelock.getTimestamp(operationId)`. The two differ after a cancel and a Gov Safe
    ///         re-schedule of the identical operation (`readyAt` is then stale, earlier or later
    ///         than the real ready time), and `readyAt` is 1 for an operation adopted after it had
    ///         already executed (GOVERNANCE_V3_DESIGN.md §21.3, Q88, Q107).
    struct QueueRecord {
        bytes32 operationId; // the timelock operation id (hashOperation of `operation(id)`)
        uint64 queuedAt; // block.timestamp of the successful queue; 0 = never queued (the replay guard)
        uint64 readyAt; // the operation's timelock timestamp at queue time: now + delay when scheduled
        //                 here; the adopted operation's timestamp otherwise (1 if it was already Done).
        //                 Never shown as the live ready time (see above)
        bool adopted; // true if the identical operation already existed (a Safe pre-schedule)
    }

    /// @notice The exact timelock operation for a proposal. Schedule it with
    ///         `schedule(target, value, data, predecessor, salt, delay)` (or any larger delay) and
    ///         execute it with `execute(target, value, data, predecessor, salt)`.
    struct Operation {
        address target; // HANS
        uint256 value; // 0
        bytes data; // abi.encodeCall(IHANSMintable.mint, (pkg.mintAmount, pkg.termsHash))
        bytes32 predecessor; // 0
        bytes32 salt; // keccak256(abi.encode(SALT_DOMAIN, deployChainId, this, voting, proposalId))
        uint256 delay; // scheduleDelay() now: max(timelock.getMinDelay(), minDelayFloor)
        bytes32 id; // keccak256(abi.encode(target, value, data, predecessor, salt)) == timelock.hashOperation
    }

    // ---------------------------------------------------------------------
    // Events (the timelock's CallScheduled / CallSalt / CallExecuted / Cancelled and HANS's
    // MergerMint record the rest, for this route and the Safe's alike)
    // ---------------------------------------------------------------------

    /// @notice Proposal `proposalId`'s mint is queued: scheduled here (`adopted == false`) or the
    ///         identical pre-scheduled operation was adopted (`adopted == true`).
    event MintQueued(
        uint256 indexed proposalId,
        bytes32 indexed operationId,
        bytes32 indexed termsHash,
        uint256 mintAmount,
        uint256 readyAt,
        bool adopted
    );

    // ---------------------------------------------------------------------
    // Errors (voting's UnknownProposal, staking's EligibleTotalNotRecorded and the timelock's own
    // errors pass through unchanged)
    // ---------------------------------------------------------------------

    error ZeroAddress();
    /// @notice Constructor: `deployChainId_` is not the chain it runs on. queue: the chain changed.
    error WrongChain(uint256 deployChainId, uint256 chainId);
    /// @notice Constructor: a zero delay floor.
    error InvalidDelayFloor();
    /// @notice Constructor: a zero queue window.
    error InvalidQueueWindow();
    /// @notice Constructor: the voting contract reads another staking contract.
    error StakingMismatch(address votingStaking);
    /// @notice Constructor: the staking contract stakes another token.
    error HansMismatch(address stakingHans);
    /// @notice Constructor: voting's week length differs from staking's (G6).
    error EpochMismatch(uint256 votingEpoch, uint256 stakingEpoch);
    /// @notice Constructor: voting's MERGER_MINT is not keccak256("HANS.MERGER_MINT.v1").
    error CategoryMismatch(bytes32 votingMergerMint);
    /// @notice Constructor and queue: HANS's owner is not the timelock.
    error TimelockNotHansOwner(address owner);
    /// @notice queue: the proposal is not a MERGER_MINT proposal.
    error NotMergerMint(uint256 proposalId, bytes32 category);
    /// @notice queue: the proposal was cancelled.
    error CancelledProposal(uint256 proposalId);
    /// @notice queue: the vote has not closed (now < endTime).
    error VotingNotClosed(uint256 proposalId, uint256 endTime);
    /// @notice queue: endTime - startTime is below minVotingPeriod (one week).
    error VotingPeriodTooShort(uint256 proposalId, uint256 votingPeriod);
    /// @notice queue: the proposal's copied quorum is below MIN_QUORUM_BPS (3000).
    error QuorumBelowFloor(uint256 proposalId, uint256 quorumBps);
    /// @notice queue: the proposal's copied approval threshold is below MIN_APPROVAL_BPS (5100).
    error ApprovalBelowFloor(uint256 proposalId, uint256 approvalBps);
    /// @notice queue (tripwire): the tally breaks yes + no <= issued <= eligibleTotal.
    error TallyInconsistent(uint256 proposalId);
    /// @notice queue: the adapter's own recomputation from the frozen tally says not passed
    ///         (E = 0, no votes cast, quorum or approval not met).
    error NotPassed(uint256 proposalId);
    /// @notice queue (tripwire): the recomputation passes but voting.state(id) is not Passed.
    error VotingDisagrees(uint256 proposalId, IHANSVoting.ProposalState state);
    /// @notice queue: the proposal's E differs from staking's record for its voting week.
    error EligibleTotalMismatch(uint256 proposalId, uint256 proposalEligibleTotal, uint256 stakingEligibleTotal);
    /// @notice queue: now >= endTime + queueWindow (the proposal is Expired).
    error QueueWindowExpired(uint256 proposalId, uint256 deadline);
    /// @notice queue: already queued (Queued, Ready, Executed or Vetoed): the replay guard.
    error AlreadyQueued(uint256 proposalId);
    /// @notice queue: `heldBy`, queued here with the same termsHash, is Queued, Ready or Executed.
    error TermsHashInUse(bytes32 termsHash, uint256 heldBy);
    /// @notice queue: the timelock has not granted this adapter PROPOSER_ROLE (or revoked it).
    error MissingProposerRole();
    /// @notice execute: the proposal was never queued here.
    error NotQueued(uint256 proposalId);

    // ---------------------------------------------------------------------
    // Constants and immutables
    // ---------------------------------------------------------------------

    /// @notice 3000: the lowest quorum (basis points of E) the adapter ever accepts (B8).
    function MIN_QUORUM_BPS() external view returns (uint256);
    /// @notice 5100: the lowest approval threshold (basis points of YES + NO) it ever accepts (B8).
    function MIN_APPROVAL_BPS() external view returns (uint256);
    /// @notice keccak256("HANS.MintQueue.v1"): the domain of every salt.
    function SALT_DOMAIN() external view returns (bytes32);
    /// @notice keccak256("HANS.MERGER_MINT.v1"): the only category the adapter queues.
    function MERGER_MINT() external view returns (bytes32);
    /// @notice The HANS TimelockController (HANS's owner) the adapter schedules into.
    function timelock() external view returns (TimelockController);
    /// @notice The HANS token: the one and only target of every operation.
    function hans() external view returns (IERC20);
    /// @notice The one HANSVoting whose proposals this adapter queues (immutable).
    function voting() external view returns (IHANSVoting);
    /// @notice The staking contract whose E records the adapter cross-checks (voting.staking()).
    function staking() external view returns (IHANSStakingV3Eligibility);
    /// @notice The chain id the adapter was deployed for (== block.chainid at construction).
    function deployChainId() external view returns (uint256);
    /// @notice The adapter's own permanent minimum delay (72 h mainnet, 600 s testnet; A7).
    function minDelayFloor() external view returns (uint256);
    /// @notice How long after a vote's close it may be queued (7 days; A7).
    function queueWindow() external view returns (uint256);
    /// @notice The shortest voting period accepted: one epoch (staking.EPOCH(), 7 days on
    ///         production chains by deploy policy, A8).
    function minVotingPeriod() external view returns (uint256);

    // ---------------------------------------------------------------------
    // Mutators (permissionless)
    // ---------------------------------------------------------------------

    /// @notice Queue the mint of passed MERGER_MINT proposal `proposalId` in the timelock (or adopt
    ///         the identical pre-scheduled operation). Returns the operation id.
    function queue(uint256 proposalId) external returns (bytes32 operationId);

    /// @notice Execute the queued mint of `proposalId` through the timelock's open executor once
    ///         it is Ready. Equivalent to calling timelock.execute with `operation(proposalId)`.
    function execute(uint256 proposalId) external;

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @notice The mint pipeline state of `proposalId` (see MintStatus). Unknown ids revert with
    ///         voting's UnknownProposal.
    function status(uint256 proposalId) external view returns (MintStatus);
    /// @notice What `queue` recorded for `proposalId` (zeros if never queued): the moment of
    ///         queueing. Read the live ready time from `timelock.getTimestamp(operationId)`.
    function queueRecord(uint256 proposalId) external view returns (QueueRecord memory);
    /// @notice The proposal most recently queued here with `termsHash` (0 = none). It blocks
    ///         another queue with that termsHash while its status is Queued, Ready or Executed.
    function termsHashHolder(bytes32 termsHash) external view returns (uint256 proposalId);
    /// @notice The exact timelock operation for `proposalId`, whatever its state (the Safe route
    ///         pre-schedules with it). Unknown ids revert with voting's UnknownProposal.
    function operation(uint256 proposalId) external view returns (Operation memory);
    /// @notice max(timelock.getMinDelay(), minDelayFloor): the delay `queue` schedules with now.
    function scheduleDelay() external view returns (uint256);
}
