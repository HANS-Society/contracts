// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IHANSMintQueue, IHANSMintable} from "./interfaces/IHANSMintQueue.sol";
import {IHANSVoting} from "./interfaces/IHANSVoting.sol";
import {IHANSStakingV3Eligibility} from "./interfaces/IHANSStakingV3.sol";

/**
 * @title HANSMintQueue: the restricted mint adapter of the HANS governance pilot
 * @notice Normative specification: docs/GOVERNANCE_V3_DESIGN.md §21 ("the spec"; § numbers below).
 *         The external interface, with the full rule summary, is IHANSMintQueue. HANS's own design:
 *         no MarketDAO code, and no audit covers it.
 *
 *         WHAT IT DOES
 *           - `queue(id)` turns one passed MERGER_MINT proposal of the pinned HANSVoting into exactly
 *             one timelock operation: `HANS.mint(pkg.mintAmount, pkg.termsHash)`, target HANS,
 *             value 0, predecessor 0, a salt bound to (chain, this adapter, voting, id), and a delay
 *             of max(timelock.getMinDelay(), minDelayFloor). The caller names only the id; the
 *             package and the frozen tally come from voting, the denominator is cross-checked
 *             against staking's own record, and the result is recomputed here with immutable floors
 *             (30% quorum, 51% approval, one full week of voting). If the Gov Safe already scheduled
 *             the identical operation (`operation(id)`), it is adopted instead of scheduled twice.
 *           - `execute(id)` is a thin wrapper over the timelock's open `execute`.
 *           - `status(id)` derives the pipeline state from voting, this adapter's record and the
 *             timelock; nothing ever needs a keeper write to change status.
 *
 *         WHAT IT CAN NEVER DO (MQ9)
 *           It holds the timelock's PROPOSER role only. Its only timelock writes are ONE `schedule`
 *           call site (target HANS, value 0, predecessor 0) and ONE `execute` call site. It never
 *           cancels, grants, revokes, renounces, changes the delay, batches, mints directly, moves
 *           assets, or calls any address other than its four immutables. No owner, setter, pause,
 *           upgrade, delegatecall, selfdestruct, try/catch, payable entry point or generic call.
 *           Any failure reverts the whole call and changes nothing, so a passed proposal stays
 *           queueable until its window closes, and a Ready operation stays executable.
 *
 *         No reentrancy guard (Q94): every external call goes to pinned, immutable, trusted code
 *         that makes no callback (`schedule` calls nothing; `execute` calls only HANS.mint, which has
 *         no hooks), and `queue` writes all its state before its one interaction anyway.
 */
contract HANSMintQueue is IHANSMintQueue {
    // ---------------------------------------------------------------------
    // Constants and immutables (§21.2)
    // ---------------------------------------------------------------------

    /// @inheritdoc IHANSMintQueue
    uint256 public constant MIN_QUORUM_BPS = 3000;
    /// @inheritdoc IHANSMintQueue
    uint256 public constant MIN_APPROVAL_BPS = 5100;
    /// @inheritdoc IHANSMintQueue
    bytes32 public constant SALT_DOMAIN = keccak256("HANS.MintQueue.v1");
    /// @inheritdoc IHANSMintQueue
    bytes32 public constant MERGER_MINT = keccak256("HANS.MERGER_MINT.v1");
    /// @dev OpenZeppelin 5.7.0's TimelockController.PROPOSER_ROLE (a test checks equality).
    bytes32 private constant PROPOSER_ROLE = keccak256("PROPOSER_ROLE");
    uint256 private constant BPS = 10_000;

    /// @inheritdoc IHANSMintQueue
    TimelockController public immutable timelock;
    /// @inheritdoc IHANSMintQueue
    IERC20 public immutable hans;
    /// @inheritdoc IHANSMintQueue
    IHANSVoting public immutable voting;
    /// @inheritdoc IHANSMintQueue
    IHANSStakingV3Eligibility public immutable staking;
    /// @inheritdoc IHANSMintQueue
    uint256 public immutable deployChainId;
    /// @inheritdoc IHANSMintQueue
    uint256 public immutable minDelayFloor;
    /// @inheritdoc IHANSMintQueue
    uint256 public immutable queueWindow;
    /// @inheritdoc IHANSMintQueue
    uint256 public immutable minVotingPeriod;

    // ---------------------------------------------------------------------
    // Storage (§21.3): written once per proposal by a successful queue, never changed or deleted
    // ---------------------------------------------------------------------

    /// @dev Internal layout; the external view is IHANSMintQueue.QueueRecord.
    struct RecordData {
        bytes32 operationId; // slot 0: the timelock operation id of this proposal's mint
        uint64 queuedAt; // slot 1: t of the successful queue; 0 = never queued (the replay guard)
        uint64 readyAt; // slot 1: the operation's timelock timestamp at queue time (Q97)
        bool adopted; // slot 1: the identical operation already existed (136 of 256 bits)
    }

    mapping(uint256 proposalId => RecordData) private _records;

    /// @inheritdoc IHANSMintQueue
    /// @dev Overwritten only by a later successful queue with the same termsHash, which requires
    ///      this holder's operation to be Unset (Vetoed) (§21.6.2 step 15, Q87).
    mapping(bytes32 termsHash => uint256 proposalId) public termsHashHolder;

    // ---------------------------------------------------------------------
    // Constructor (§21.6.1): the wiring is checked once and can never change
    // ---------------------------------------------------------------------

    /// @param timelock_ The OZ 5.7.0 TimelockController that owns HANS (the adapter's PROPOSER
    ///        role is granted later by a timelocked grantRole, §21.12).
    /// @param hans_ The HANS token (== staking_.hans()).
    /// @param voting_ The one HANSVoting whose proposals this adapter queues.
    /// @param staking_ The HANSStakingV3 that voting_ reads (== voting_.staking()).
    /// @param deployChainId_ Must equal block.chainid (Q89).
    /// @param minDelayFloor_ The adapter's own minimum delay: 259,200 s mainnet, 600 s testnets (A7).
    /// @param queueWindow_ How long after a vote's close it may be queued: 604,800 s (A7; R1: Q91).
    constructor(
        TimelockController timelock_,
        IERC20 hans_,
        IHANSVoting voting_,
        IHANSStakingV3Eligibility staking_,
        uint256 deployChainId_,
        uint256 minDelayFloor_,
        uint256 queueWindow_
    ) {
        // 1. Zero addresses.
        if (
            address(timelock_) == address(0) || address(hans_) == address(0) || address(voting_) == address(0)
                || address(staking_) == address(0)
        ) revert ZeroAddress();
        // 2. The chain it is deployed for.
        if (deployChainId_ != block.chainid) revert WrongChain(deployChainId_, block.chainid);
        // 3. The two A7 numbers (their production values are pinned by the deploy checks, Q91).
        if (minDelayFloor_ == 0) revert InvalidDelayFloor();
        if (queueWindow_ == 0) revert InvalidQueueWindow();
        // 4. Voting reads this staking (so the E cross-check compares like with like). An address
        //    without voting's ABI reverts here, as intended. staking.voting() is deliberately NOT
        //    checked: a replacement voting's adapter is deployed before setVoting (Q90).
        address votingStaking = address(voting_.staking());
        if (votingStaking != address(staking_)) revert StakingMismatch(votingStaking);
        // 5. Staking stakes this token (with 4: voting.hans() == hans too).
        address stakingHans = address(staking_.hans());
        if (stakingHans != address(hans_)) revert HansMismatch(stakingHans);
        // 6. One week length everywhere (G6).
        uint256 epochLength = staking_.EPOCH();
        uint256 votingEpoch = voting_.EPOCH();
        if (votingEpoch != epochLength) revert EpochMismatch(votingEpoch, epochLength);
        // 7. The category this adapter serves is voting's MERGER_MINT.
        bytes32 votingMergerMint = voting_.MERGER_MINT();
        if (votingMergerMint != MERGER_MINT) revert CategoryMismatch(votingMergerMint);
        // 8. The timelock owns HANS (an operation could never execute otherwise).
        address owner = IHANSMintable(address(hans_)).owner();
        if (owner != address(timelock_)) revert TimelockNotHansOwner(owner);
        // 9. Store.
        timelock = timelock_;
        hans = hans_;
        voting = voting_;
        staking = staking_;
        deployChainId = deployChainId_;
        minDelayFloor = minDelayFloor_;
        queueWindow = queueWindow_;
        minVotingPeriod = epochLength; // one epoch: 7 days on production chains (A8, Q91)
    }

    // ---------------------------------------------------------------------
    // Mutators (permissionless)
    // ---------------------------------------------------------------------

    /// @inheritdoc IHANSMintQueue
    /// @dev Checks (steps 1-17, in the normative order) all run before any effect; then the record
    ///      and the event; the one interaction (schedule) comes last. No try/catch: any revert,
    ///      including one inside `schedule`, leaves the proposal Passed and retryable (PoC9).
    function queue(uint256 proposalId) external returns (bytes32 operationId) {
        IHANSVoting.MintRequest memory r = _checkQueueable(proposalId);

        // 18. The operation (§21.5).
        bytes memory data = _mintData(r.mintAmount, r.termsHash);
        bytes32 salt = _salt(proposalId);
        operationId = _operationId(data, salt);
        uint256 delay = scheduleDelay();

        // 19. Adopt the identical operation if a proposer (the Gov Safe) already scheduled it with
        //     operation(id), in any state and with any delay (Q85); otherwise schedule it below.
        bool adopted = timelock.isOperation(operationId);
        uint256 readyAt = adopted ? timelock.getTimestamp(operationId) : block.timestamp + delay;

        // 20. Effects: the record is written once and never changed (MQ3).
        _records[proposalId] = RecordData({
            operationId: operationId,
            queuedAt: SafeCast.toUint64(block.timestamp),
            readyAt: SafeCast.toUint64(readyAt),
            adopted: adopted
        });
        termsHashHolder[r.termsHash] = proposalId;

        // 21.
        emit MintQueued(proposalId, operationId, r.termsHash, r.mintAmount, readyAt, adopted);

        // 22. Interaction, last. THE one schedule call site (MQ1, MQ9): target HANS, value 0,
        //     predecessor 0. The timelock stores exactly block.timestamp + delay (== readyAt).
        if (!adopted) timelock.schedule(address(hans), 0, data, bytes32(0), salt, delay);
    }

    /// @inheritdoc IHANSMintQueue
    /// @dev Everything else is the timelock's: it requires the operation to be Ready, calls
    ///      HANS.mint (which mints to the LIVE treasury and emits MergerMint), emits CallExecuted and
    ///      marks it Done only after the mint succeeded. No event of its own (Q93): both routes leave
    ///      the same record. Relies on B16's open executor; a revert leaves it Ready and retryable.
    function execute(uint256 proposalId) external {
        // 1. Only mints this adapter queued (an unadopted Safe pre-schedule goes to the timelock).
        if (_records[proposalId].queuedAt == 0) revert NotQueued(proposalId);
        // 2. The package is immutable (V5), so this rebuilds exactly the recorded operation.
        IHANSVoting.MintRequest memory r = voting.mintRequest(proposalId);
        // 3. THE one execute call site (MQ9), with no value.
        timelock.execute(address(hans), 0, _mintData(r.mintAmount, r.termsHash), bytes32(0), _salt(proposalId));
    }

    // ---------------------------------------------------------------------
    // Views (§21.6.4)
    // ---------------------------------------------------------------------

    /// @inheritdoc IHANSMintQueue
    /// @dev §21.4, normative. A queued proposal mirrors its timelock operation (Q88); otherwise
    ///      voting's state, with Passed split by the queue window (Q82: the adapter's own checks
    ///      are answered by simulating queue). Voting's state is read from the same mintRequest
    ///      call that gives endTime (Q92).
    function status(uint256 proposalId) external view returns (MintStatus) {
        RecordData storage rec = _records[proposalId];
        if (rec.queuedAt != 0) {
            TimelockController.OperationState s = timelock.getOperationState(rec.operationId);
            if (s == TimelockController.OperationState.Waiting) return MintStatus.Queued;
            if (s == TimelockController.OperationState.Ready) return MintStatus.Ready;
            if (s == TimelockController.OperationState.Done) return MintStatus.Executed; // only after the mint
            return MintStatus.Vetoed; // Unset again: only a cancel gets there (OZ 5.7.0)
        }
        IHANSVoting.MintRequest memory r = voting.mintRequest(proposalId); // unknown ids revert
        IHANSVoting.ProposalState ps = r.state;
        if (ps == IHANSVoting.ProposalState.Passed) {
            return block.timestamp < r.endTime + queueWindow ? MintStatus.Passed : MintStatus.Expired;
        }
        if (ps == IHANSVoting.ProposalState.Upcoming) return MintStatus.Upcoming;
        if (ps == IHANSVoting.ProposalState.Voting) return MintStatus.Voting;
        if (ps == IHANSVoting.ProposalState.Failed) return MintStatus.Failed;
        return MintStatus.Cancelled;
    }

    /// @inheritdoc IHANSMintQueue
    function queueRecord(uint256 proposalId) external view returns (QueueRecord memory) {
        RecordData storage rec = _records[proposalId];
        return
            QueueRecord({
                operationId: rec.operationId, queuedAt: rec.queuedAt, readyAt: rec.readyAt, adopted: rec.adopted
            });
    }

    /// @inheritdoc IHANSMintQueue
    function operation(uint256 proposalId) external view returns (Operation memory op) {
        IHANSVoting.MintRequest memory r = voting.mintRequest(proposalId); // unknown ids revert
        op.target = address(hans);
        op.value = 0;
        op.data = _mintData(r.mintAmount, r.termsHash);
        op.predecessor = bytes32(0);
        op.salt = _salt(proposalId);
        op.delay = scheduleDelay();
        op.id = _operationId(op.data, op.salt);
    }

    /// @inheritdoc IHANSMintQueue
    /// @dev Never below the floor, even if governance lowers the timelock's minDelay later; never
    ///      below the timelock's own minDelay, which `schedule` requires.
    function scheduleDelay() public view returns (uint256) {
        return Math.max(timelock.getMinDelay(), minDelayFloor);
    }

    // ---------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------

    /// @dev §21.6.2 steps 1-17, in the normative order (ARCHITECTURE §2.6's, with Q83's two
    ///      placements). Every failure reverts before any effect (MQ2, MQ10).
    function _checkQueueable(uint256 id) private view returns (IHANSVoting.MintRequest memory r) {
        // 1. This chain (a chain split keeps the old chain id in the salt, Q89).
        if (block.chainid != deployChainId) revert WrongChain(deployChainId, block.chainid);
        // 2. The pinned voting is the only source: an unknown id reverts UnknownProposal there.
        r = voting.mintRequest(id);
        // 3-4. Authenticate the type and that it was never cancelled.
        if (r.category != MERGER_MINT) revert NotMergerMint(id, r.category);
        if (r.cancelled) revert CancelledProposal(id);
        // 5. No scheduling before the full close (handover §6, §14).
        if (block.timestamp < r.endTime) revert VotingNotClosed(id, r.endTime);
        // 6. One full epoch of voting (tripwire with the real voting: end - start == EPOCH).
        uint256 period = r.endTime > r.startTime ? r.endTime - r.startTime : 0;
        if (period < minVotingPeriod) revert VotingPeriodTooShort(id, period);
        // 7-8. The adapter's own permanent floors, on the proposal's COPIED thresholds (B8).
        if (r.quorumBps < MIN_QUORUM_BPS) revert QuorumBelowFloor(id, r.quorumBps);
        if (r.approvalBps < MIN_APPROVAL_BPS) revert ApprovalBelowFloor(id, r.approvalBps);
        // 9. Y + N <= I <= E (tripwire: V1), left to right so I - Y cannot underflow and C = Y + N
        //    cannot overflow below.
        if (r.issued > r.eligibleTotal || r.yes > r.issued || r.no > r.issued - r.yes) revert TallyInconsistent(id);
        // 10. The result, recomputed here from the frozen tally (T13).
        if (!_passes(r.eligibleTotal, r.yes, r.no, r.quorumBps, r.approvalBps)) revert NotPassed(id);
        // 11. AND voting's own verdict: both layers must agree (tripwire by Lemma MQ-A, Q92).
        IHANSVoting.ProposalState s = voting.state(id);
        if (s != IHANSVoting.ProposalState.Passed) revert VotingDisagrees(id, s);
        // 12. The independent denominator check against staking's immutable record (tripwire: V4).
        //     An unrecorded week reverts EligibleTotalNotRecorded in staking: fail closed.
        uint256 recorded = staking.eligibleAt(r.epoch);
        if (recorded != r.eligibleTotal) revert EligibleTotalMismatch(id, r.eligibleTotal, recorded);
        // 13. The queue window (A7): from the close for queueWindow seconds, then Expired for ever.
        uint256 deadline = r.endTime + queueWindow;
        if (block.timestamp >= deadline) revert QueueWindowExpired(id, deadline);
        // 14. The replay guard: queued once, ever (Queued, Ready, Executed and Vetoed alike).
        if (_records[id].queuedAt != 0) revert AlreadyQueued(id);
        // 15. termsHash (A7): no other proposal queued here with the same hash may be Queued, Ready
        //     or Executed. A holder whose operation is Unset was vetoed and no longer blocks (Q87).
        uint256 holder = termsHashHolder[r.termsHash];
        if (
            holder != 0
                && timelock.getOperationState(_records[holder].operationId) != TimelockController.OperationState.Unset
        ) revert TermsHashInUse(r.termsHash, holder);
        // 16-17. Clear early errors, also on the adoption path (Q84).
        address owner = IHANSMintable(address(hans)).owner();
        if (owner != address(timelock)) revert TimelockNotHansOwner(owner);
        if (!timelock.hasRole(PROPOSER_ROLE, address(this))) revert MissingProposerRole();
    }

    /// @dev The pass rule (§21.5), written here independently of voting (T3) and evaluated on the
    ///      proposal's copied thresholds: E > 0, C > 0, C >= ceil(q * E / 10^4) and
    ///      Y >= ceil(a * C / 10^4), with C = Y + N. For integers, C * 10^4 >= q * E <=>
    ///      C >= ceil(q * E / 10^4), and mulDiv forms the products in 512 bits, so it is exact.
    ///      After step 9 and the floors, E > 0 and C > 0 are implied; both are kept as written
    ///      (§21.5, the E0Redundant / C0Redundant controls).
    function _passes(uint256 e, uint256 y, uint256 n, uint256 q, uint256 a) internal pure returns (bool) {
        uint256 c = y + n;
        return e > 0 && c > 0 && c >= Math.mulDiv(q, e, BPS, Math.Rounding.Ceil)
            && y >= Math.mulDiv(a, c, BPS, Math.Rounding.Ceil);
    }

    /// @dev The operation's calldata: exactly HANS.mint(amount, termsHash) (selector 0x1801fbe5).
    function _mintData(uint256 amount, bytes32 termsHash) private pure returns (bytes memory) {
        return abi.encodeCall(IHANSMintable.mint, (amount, termsHash));
    }

    /// @dev Bound to the chain, this adapter, its voting contract and the proposal id (FINAL-PLAN
    ///      item 4): no two proposals, adapters, voting contracts or chains share an operation id.
    function _salt(uint256 proposalId) private view returns (bytes32) {
        return keccak256(abi.encode(SALT_DOMAIN, deployChainId, address(this), address(voting), proposalId));
    }

    /// @dev TimelockController.hashOperation(hans, 0, data, 0, salt), computed locally (MQ4).
    function _operationId(bytes memory data, bytes32 salt) private view returns (bytes32) {
        return keccak256(abi.encode(address(hans), uint256(0), data, bytes32(0), salt));
    }
}
