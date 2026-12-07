// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC1155MetadataURI} from "@openzeppelin/contracts/token/ERC1155/extensions/IERC1155MetadataURI.sol";
import {IHANSVotingIssuer} from "./IHANSVotingIssuer.sol";
import {IHANSStakingV3Eligibility} from "./IHANSStakingV3.sol";

/**
 * @title IHANSVoting
 * @notice Full external interface of HANSVoting ("HANS Ballots"), the merger-voting contract of
 *         the HANS governance pilot. Normative specification: docs/GOVERNANCE_V3_DESIGN.md §19.
 *
 *         Voting mechanism after MarketDAO (github.com/evronm/marketDAO @ 0a7b7ce, MIT): one
 *         ERC-1155 ballot id per proposal, ballots claimed on demand, tradeable during a fixed
 *         election, YES/NO tally. No MarketDAO code is used, and no audit of MarketDAO covers
 *         this contract.
 *
 *         Summary (FINAL-PLAN decisions in brackets):
 *           - One vote = one staking week [A2]. A proposal of week B opens at B * EPOCH (the
 *             snapshot boundary) and closes at (B + 1) * EPOCH. It must be created at least
 *             `minNotice` before it opens and at most `maxLeadEpochs` weeks ahead. EPOCH is read
 *             from staking at construction.
 *           - Proposers: a governance-managed list, the Gov Safe only at deploy [A5]. A proposer
 *             may cancel a proposal only while it is Upcoming [B7]. At most 8 proposals per week
 *             [B10]. The merger package is stored in full and never edited.
 *           - Policies per category, set only by governance (the timelock), copied into each
 *             proposal at creation; MERGER_MINT is seeded {3000, 5100, enabled} [B8].
 *           - Ballots are issued only by staking's claimBallots -> issue [P1, P2]: a KEEP choice
 *             mints ballots, YES/NO tally directly ("Claim & vote"). Ballot id == proposal id.
 *           - vote() burns the caller's own ballots; votes are final; YES/NO may be split [B6].
 *           - Ballots move (mint, transfer, burn) only while their proposal is Voting, never to
 *             the live Treasury (hans.treasury()), and the Treasury can never claim or cast [A3].
 *             After the close they stay frozen in place as the historical record.
 *           - The outcome is a pure view: Passed iff not cancelled, the week has closed, E > 0,
 *             C > 0, C * 10000 >= quorumBps * E and Y * 10000 >= approvalBps * C (C = Y + N),
 *             evaluated exactly with no overflow for any uint256 values.
 *           - Governance (the timelock) can only change the proposer list and the category
 *             policies. Nothing can change an existing proposal, a ballot or a tally.
 */
interface IHANSVoting is IHANSVotingIssuer, IERC1155MetadataURI {
    // ---------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------

    /// @notice Lifecycle of a proposal (a pure function of its stored fields and the time).
    ///         Upcoming: now < startTime. Voting: startTime <= now < endTime. Passed / Failed:
    ///         now >= endTime (final). Cancelled: cancelled while Upcoming (final).
    enum ProposalState {
        Upcoming,
        Voting,
        Passed,
        Failed,
        Cancelled
    }

    /// @notice Thresholds of a category, in basis points of 10,000. Copied into each proposal at
    ///         creation; later changes never touch an existing proposal.
    struct Policy {
        uint16 quorumBps; // C * 10000 >= quorumBps * E
        uint16 approvalBps; // Y * 10000 >= approvalBps * C
        bool enabled; // createProposal refuses a disabled (or never-set) category
    }

    /// @notice The merger package (handover §8.1), stored in full and fixed at creation.
    struct MergerPackage {
        uint256 mintAmount; // exact HANS to mint (> 0)
        bytes32 termsHash; // keccak256 of the published terms document; the HANS.mint memoHash (!= 0)
        uint256 oldChainId; // chain of the merging project's token
        address oldToken; // the merging project's token (!= 0)
        uint256 oldTokenTotal; // exact total old-token amount of the fixed swap terms (> 0)
        uint64 offerDuration; // offer window after the mint, 1 day .. 365 days (HANSMergeOffers bounds)
        // The post-mint offer mechanism (B12): the pinned HANSMergeOffers v3, whose leftovers drip
        // to stakers over 12 weeks (LeftoverStream). With the terms document's unused-allocation
        // clause, this is how the package states the leftover rule. Stored as given (spec Q28, Q51).
        address offersContract;
        string projectName;
        string termsURI; // where the terms document hashed into termsHash is published
    }

    /// @notice Everything about one proposal (returned by `proposal`).
    struct Proposal {
        bytes32 category;
        uint256 epoch; // B, the voting week
        uint256 startTime; // B * EPOCH: voting opens; the snapshot boundary
        uint256 endTime; // (B + 1) * EPOCH: voting closes; the hold end of every claim of week B
        uint256 quorumBps; // copied from policyOf(category) at creation
        uint256 approvalBps; // copied from policyOf(category) at creation
        address proposer;
        bool cancelled;
        bool opened; // eligibleTotal recorded (by open() or by the week's first claim)
        uint256 eligibleTotal; // E = staking.eligibleAt(epoch) once opened, else 0
        uint256 issued; // ballots issued from staking claims (minted for KEEP, tallied for YES/NO)
        uint256 yes; // Y
        uint256 no; // N
        ProposalState state; // state() now
        MergerPackage pkg;
    }

    /// @notice The live count of one proposal (returned by `tally`).
    struct Tally {
        uint256 eligibleTotal; // E (0 until opened; before that a page reads staking: spec §19.12)
        uint256 issued;
        uint256 yes; // Y
        uint256 no; // N
        uint256 cast; // C = Y + N
        uint256 uncast; // issued - C: ballots in circulation (the sum of all balances of this id)
        uint256 quorumVotes; // ceil(quorumBps * E / 10000): the smallest C that meets quorum
        bool quorumMet; // E > 0 && C > 0 && C * 10000 >= quorumBps * E
        bool approvalMet; // C > 0 && Y * 10000 >= approvalBps * C
    }

    /// @notice What the mint-queue adapter needs to authenticate and recompute a result, with no
    ///         strings (bounded gas when read on-chain; returned by `mintRequest`).
    struct MintRequest {
        bytes32 category;
        uint256 epoch;
        uint256 startTime;
        uint256 endTime;
        uint256 quorumBps;
        uint256 approvalBps;
        bool cancelled;
        bool opened;
        uint256 eligibleTotal;
        uint256 issued;
        uint256 yes;
        uint256 no;
        uint256 mintAmount;
        bytes32 termsHash;
        ProposalState state;
    }

    // ---------------------------------------------------------------------
    // Events (ERC-1155's TransferSingle / TransferBatch record every mint, transfer and burn)
    // ---------------------------------------------------------------------

    /// @notice A proposal was created for voting week `epoch`, with its full package.
    event ProposalCreated(
        uint256 indexed proposalId,
        uint256 indexed epoch,
        bytes32 indexed termsHash,
        bytes32 category,
        address proposer,
        uint256 quorumBps,
        uint256 approvalBps,
        MergerPackage pkg
    );
    /// @notice A proposal was cancelled while Upcoming (B7).
    event ProposalCancelled(uint256 indexed proposalId, address indexed by);
    /// @notice The proposal's eligible total E was recorded (by open() or the week's first claim).
    event ProposalOpened(uint256 indexed proposalId, uint256 indexed epoch, uint256 eligibleTotal);
    /// @notice `amount` ballots of `proposalId` were issued to `owner` by a staking claim;
    ///         `choice` is BALLOT_CHOICE_KEEP (minted), _YES or _NO (tallied directly).
    event BallotsIssued(uint256 indexed proposalId, address indexed owner, uint256 amount, uint8 choice);
    /// @notice A vote was cast: by claim (Claim & vote) or by burning ballots (vote()).
    event VoteCast(uint256 indexed proposalId, address indexed voter, bool support, uint256 amount);
    /// @notice The proposer list changed (constructor, then governance only).
    event ProposerSet(address indexed account, bool allowed);
    /// @notice A category policy changed (constructor seed, then governance only).
    event PolicySet(bytes32 indexed category, uint16 quorumBps, uint16 approvalBps, bool enabled);

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    error ZeroAddress();
    error ZeroAmount();
    /// @notice Constructor: no proposal could ever satisfy both the notice and the lead rule.
    error InvalidCalendar(uint256 minNotice, uint256 maxLeadEpochs);
    error OnlyGovernance();
    error OnlyStaking();
    error NotProposer(address account);
    /// @notice setPolicy: category 0, or a threshold above 10,000 basis points.
    error InvalidPolicy(bytes32 category);
    error CategoryDisabled(bytes32 category);
    /// @notice createProposal: the week opens less than minNotice from now.
    error VotingWeekTooSoon(uint256 epoch, uint256 earliestEpoch);
    /// @notice createProposal: the week is more than maxLeadEpochs weeks ahead.
    error VotingWeekTooFar(uint256 epoch, uint256 latestEpoch);
    /// @notice createProposal: the week already has MAX_PROPOSALS_PER_EPOCH proposals.
    error WeekFull(uint256 epoch);
    error ZeroMintAmount();
    error ZeroTermsHash();
    error ZeroOldToken();
    error ZeroOldTokenTotal();
    error InvalidOfferDuration(uint256 offerDuration);
    error UnknownProposal(uint256 proposalId);
    /// @notice cancelProposal: already cancelled, or voting has opened.
    error NotUpcoming(uint256 proposalId);
    /// @notice vote: the proposal is not in its voting week (or is cancelled).
    error NotVoting(uint256 proposalId);
    /// @notice issue / open: `epoch` is not the current week.
    error NotCurrentWeek(uint256 epoch, uint256 currentEpoch);
    /// @notice The live Treasury may not receive, be issued or cast ballots (A3).
    error TreasuryNotAllowed(address account);
    error ChoicesLengthMismatch(uint256 length, uint256 proposalCount);
    error InvalidChoice(uint256 index, uint8 choice);
    /// @notice issue: every proposal of the week is cancelled (or the week has none).
    error NoLiveProposal(uint256 epoch);
    /// @notice issue: tripwire; staking's guarantee G3 makes it unreachable.
    error IssuedExceedsEligible(uint256 proposalId, uint256 issued, uint256 eligibleTotal);
    /// @notice Ballots of `proposalId` cannot move now: it is not Voting (or does not exist).
    error BallotsFrozen(uint256 proposalId);
    /// @notice Tripwire: a mint not made by issue, or a burn not of the caller's own ballots.
    error BallotRouteNotAllowed();

    // ---------------------------------------------------------------------
    // Constants and immutables
    // ---------------------------------------------------------------------

    /// @notice keccak256("HANS.MERGER_MINT.v1"), the pilot's only category.
    function MERGER_MINT() external view returns (bytes32);
    /// @notice 8 (B10, gas safety: issue loops over every proposal of the week).
    function MAX_PROPOSALS_PER_EPOCH() external view returns (uint256);
    function MIN_OFFER_DURATION() external view returns (uint256); // 1 days
    function MAX_OFFER_DURATION() external view returns (uint256); // 365 days
    /// @notice Week length, read from staking at construction (604,800 s on production chains).
    function EPOCH() external view returns (uint256);
    /// @notice Least time between creating a proposal and its opening (24 h in production, A2).
    function minNotice() external view returns (uint256);
    /// @notice Most weeks ahead a proposal may be scheduled (4 in production, A2).
    function maxLeadEpochs() external view returns (uint256);
    function staking() external view returns (IHANSStakingV3Eligibility);
    /// @notice The HANS token (staking.hans()); its live treasury() is the excluded Treasury.
    function hans() external view returns (IERC20);
    /// @notice The only caller of setProposer and setPolicy (the HANS timelock).
    function governance() external view returns (address);

    // ---------------------------------------------------------------------
    // Mutators
    // ---------------------------------------------------------------------

    /// @notice Create a proposal for voting week `epoch` (proposers only). Returns its id (from 1),
    ///         which is also its ballot id.
    function createProposal(bytes32 category, uint256 epoch, MergerPackage calldata pkg)
        external
        returns (uint256 proposalId);

    /// @notice Cancel an Upcoming proposal (any proposer). It keeps its slot in its week.
    function cancelProposal(uint256 proposalId) external;

    /// @notice Record E = staking.eligibleAt(epoch) on every live, unopened proposal of the
    ///         current week `epoch` (permissionless; checkpoints staking first if needed).
    ///         Returns how many proposals it opened (0 is not an error).
    function open(uint256 epoch) external returns (uint256 opened);

    /// @notice Cast `amount` of your own ballots of `proposalId` YES (`support`) or NO, burning
    ///         them. Final; may be split across several calls.
    function vote(uint256 proposalId, bool support, uint256 amount) external;

    /// @notice Add or remove a proposer (governance only).
    function setProposer(address account, bool allowed) external;

    /// @notice Set a category's policy (governance only). Never changes existing proposals.
    function setPolicy(bytes32 category, Policy calldata policy) external;

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @notice block.timestamp / EPOCH.
    function currentEpoch() external view returns (uint256);
    function isProposer(address account) external view returns (bool);
    function policyOf(bytes32 category) external view returns (uint16 quorumBps, uint16 approvalBps, bool enabled);
    /// @notice Number of proposals ever created (ids are 1 .. proposalCount).
    function proposalCount() external view returns (uint256);
    /// @notice Every proposal id of voting week `epoch`, cancelled ones included, in creation order.
    function proposalIdsIn(uint256 epoch) external view returns (uint256[] memory);
    /// @notice The weeks a proposal created now may name: [earliestEpoch, latestEpoch].
    function creatableEpochs() external view returns (uint256 earliestEpoch, uint256 latestEpoch);
    function proposal(uint256 proposalId) external view returns (Proposal memory);
    function state(uint256 proposalId) external view returns (ProposalState);
    function tally(uint256 proposalId) external view returns (Tally memory);
    function mintRequest(uint256 proposalId) external view returns (MintRequest memory);
}
