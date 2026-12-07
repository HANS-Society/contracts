// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {StakedHANS} from "../StakedHANS.sol";
import {IHANSVotingIssuer} from "./IHANSVotingIssuer.sol";

/// @notice The one HANSToken read staking v3 makes: the live Treasury address (B4 exclusion).
interface IHANSTreasurySource {
    function treasury() external view returns (address);
}

/**
 * @title IHANSStakingV3Eligibility
 * @notice The narrow part of HANSStakingV3 that HANSVoting and HANSMintQueue rely on
 *         (docs/GOVERNANCE_V3_DESIGN.md §12). Everything here is exact and integer.
 *
 *         Week `e` is [e * EPOCH, (e + 1) * EPOCH). E(e), the eligible total of week e, is the
 *         exact sum of every non-excluded position's ramp-adjusted eligibility at boundary e. It
 *         is fixed for the whole week (nothing done during week e changes it) and, once recorded,
 *         never changes.
 */
interface IHANSStakingV3Eligibility {
    /// @notice Week length in seconds (deploy-time immutable; 604,800 on every production chain).
    function EPOCH() external view returns (uint256);

    /// @notice block.timestamp / EPOCH.
    function currentEpoch() external view returns (uint256);

    /// @notice Last week boundary processed by a transaction.
    function lastEpoch() external view returns (uint256);

    /// @notice Process up to `maxEpochs` elapsed boundaries (permissionless). With
    ///         type(uint256).max it always lands on the current week and records E(current week).
    function checkpoint(uint256 maxEpochs) external returns (uint256 epoch);

    /// @notice E(current week), exact, with no transaction needed.
    function eligibleTotal() external view returns (uint256);

    /// @notice The recorded E(epoch). Reverts EligibleTotalNotRecorded(epoch) if no transaction
    ///         ever landed on that week (fail-closed: never returns a guess).
    function eligibleAt(uint256 epoch) external view returns (uint256);

    /// @notice Raw record: E(epoch) + 1, or 0 if not recorded.
    function eligibleAtPlusOne(uint256 epoch) external view returns (uint256);

    /// @notice The voting contract `claimBallots` issues through (timelock-replaceable, A4).
    function voting() external view returns (IHANSVotingIssuer);

    /// @notice The HANS token.
    function hans() external view returns (IERC20);
}

/**
 * @title IHANSStakingV3
 * @notice Full external interface of HANSStakingV3: v2's lock / distribution / receipt engine
 *         (unchanged), plus the 10% -> 0 linear early-exit penalty, the 10% -> 100% eligibility
 *         ramp, mature renewal, the weekly voting hold, the exact weekly eligible total and
 *         Treasury exclusion. Normative specification: docs/GOVERNANCE_V3_DESIGN.md.
 */
interface IHANSStakingV3 is IHANSStakingV3Eligibility {
    // ---------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------

    /// @notice v2's exact 5-word position tuple, built in memory from the CURRENT term, so every
    ///         v2 decoder (seed checks, PlanOffer, earn backend, profile SDK) keeps working.
    ///         `withdrawn` means closed (redeemed or early-exited).
    struct Position {
        uint128 hansAmount;
        uint128 sHansMinted;
        uint64 unlockTime;
        bool withdrawn;
        uint64 startTime;
    }

    /// @notice (base, slope) contribution of terms to the eligible total; slope = sum of 9r.
    struct EligDelta {
        uint128 base;
        uint128 slope;
    }

    /// @notice Position lifecycle as of now. Joining: now < startTime. Active: startTime <= now <
    ///         unlockTime. Matured: now >= unlockTime, awaiting redeem or renew (0 active
    ///         eligibility, earned eligibility kept). Closed: redeemed or early-exited (terminal).
    enum PositionState {
        Joining,
        Active,
        Matured,
        Closed
    }

    /// @notice Everything about one position (GOVERNANCE_V3_DESIGN.md §9.2).
    struct PositionDetails {
        uint256 hansAmount; // P, principal (never changes)
        uint256 allocation; // A, sHANS of the current term
        uint256 lockWeeks; // w of the current term
        uint256 startTime; // S = s * EPOCH
        uint256 unlockTime; // U = u * EPOCH
        uint256 prevWeeks; // weeks of the term completed before the last renewal (0 = never renewed)
        uint256 retained; // M, the fully eligible part carried over by renewal
        uint256 ramping; // R = A - M
        uint256 rampUnit; // r = floor(R / (10 w))
        PositionState state;
        bool excluded; // Treasury position (sticky)
        uint256 eligibleNow; // eligibility at the current week (0 if closed, excluded or not active)
        uint256 eligibleNextWeek; // eligibility at the next week if nothing is done (projection)
        uint256 earned; // fully eligible part: M during a term, A once matured, 0 if closed/excluded
        uint256 penaltyNow; // HANS an early exit would cost now (0 if matured or closed)
        uint256 claimEpoch; // last week ballots were claimed (0 = never)
        uint256 holdUntil; // (claimEpoch + 1) * EPOCH while that is in the future, else 0
        uint256 pendingDistribution; // as pendingDistribution(user, id)
    }

    /// @notice What renew(id, newWeeks) would do (as if renewed now, or at maturity if not yet
    ///         matured). sHansDelta > 0 is minted to the owner; < 0 is burned from the owner.
    struct RenewPreview {
        uint256 allocation; // A'
        uint256 retained; // M' = min(A, A')
        uint256 rampUnit; // r' = floor((A' - M') / (10 w'))
        uint256 eligibleAtStart; // M' + r' w' (0 if the renewed position would be excluded)
        int256 sHansDelta; // A' - A
        uint256 startTime; // S'
        uint256 unlockTime; // U'
        uint256 distributionPaid; // the finished term's distribution (exact once matured)
    }

    // ---------------------------------------------------------------------
    // Events (the first six are v2's, unchanged in name and fields)
    // ---------------------------------------------------------------------

    event Locked(
        address indexed user,
        uint256 indexed positionId,
        uint256 hansAmount,
        uint256 sHansMinted,
        uint256 lockWeeks,
        uint256 unlockTime
    );
    event Withdrawn(
        address indexed user,
        uint256 indexed positionId,
        uint256 hansAmount,
        uint256 distributionPaid,
        uint256 sHansBurned
    );
    event EarlyWithdrawn(
        address indexed user,
        uint256 indexed positionId,
        uint256 hansReturned,
        uint256 penaltyPaid,
        uint256 distributionForfeited,
        uint256 sHansBurned
    );
    event DistributionAdded(address indexed funder, uint256 amount);
    event Redistributed(uint256 amount);
    event DistributionParked(uint256 amount, uint256 carried);

    /// @notice A matured position started a new term (never a `Locked` event: not a deposit).
    event Renewed(
        address indexed user,
        uint256 indexed positionId,
        uint256 oldWeeks,
        uint256 newWeeks,
        uint256 oldAllocation,
        uint256 newAllocation,
        uint256 retained,
        uint256 distributionPaid,
        uint256 startTime,
        uint256 unlockTime
    );
    /// @notice A term ran to maturity and was renewed (earn: renewal counts as completing a
    ///         term, B14). Redemption is reported by `Withdrawn`, as in v2.
    event TermCompleted(address indexed user, uint256 indexed positionId, uint256 lockWeeks);
    /// @notice Ballots claimed for week `epoch` from one position; it is held until `holdUntil`.
    event BallotsClaimed(
        address indexed user, uint256 indexed positionId, uint256 indexed epoch, uint256 amount, uint256 holdUntil
    );
    /// @notice lastEpoch moved to `epoch`; `total` = E(epoch) (now recorded), `slope` = sum 9r.
    event EligibilityCheckpoint(uint256 indexed epoch, uint256 total, uint256 slope);
    /// @notice The voting contract `claimBallots` issues through changed (constructor: from 0).
    event VotingSet(address indexed previousVoting, address indexed newVoting);

    // ---------------------------------------------------------------------
    // Errors (the first nine are v2's)
    // ---------------------------------------------------------------------

    error ZeroAddress();
    error ZeroAmount();
    error InvalidDuration();
    error AmountTooSmall();
    error AmountTooLarge();
    error InvalidPosition();
    error AlreadyWithdrawn();
    error StillLocked();
    error LockExpired();

    error InvalidEpochLength(uint256 epochLength);
    error OnlyTimelock();
    error VotingHold(uint256 releaseTime);
    error InvalidClaimSize(uint256 count);
    error PositionExcluded(uint256 positionId);
    error AlreadyClaimed(uint256 positionId);
    error NotActiveThisWeek(uint256 positionId);
    error NothingToClaim(uint256 positionId);
    error EligibleTotalNotRecorded(uint256 epoch);
    error EpochInPast(uint256 epoch);
    /// @notice claimBallots named week `epoch` but landed in week `currentEpoch` (late or early).
    error ClaimWeekMismatch(uint256 epoch, uint256 currentEpoch);
    /// @notice claimBallots named voting contract `issuer` but landed while `bound` was the voting
    ///         contract (a setVoting executed between signing and execution).
    error VotingMismatch(address issuer, address bound);

    // ---------------------------------------------------------------------
    // Constants and immutables
    // ---------------------------------------------------------------------

    /// @notice v2-compatible alias of EPOCH (the LeftoverStream deploy probe reads WEEK()).
    function WEEK() external view returns (uint256);
    function MIN_LOCK_WEEKS() external view returns (uint256); // 1
    function MAX_LOCK_WEEKS() external view returns (uint256); // 104
    function EPOCH_HORIZON() external view returns (uint256); // 105
    function MAX_EARLY_EXIT_PENALTY_BPS() external view returns (uint256); // 1000 (10%)
    function MAX_CLAIM_POSITIONS() external view returns (uint256); // 50
    function MIN_EPOCH_LENGTH() external view returns (uint256); // 1 hours
    function MAX_EPOCH_LENGTH() external view returns (uint256); // 1 weeks

    function sHans() external view returns (StakedHANS);
    function timelock() external view returns (address);

    // ---------------------------------------------------------------------
    // v2 distribution state (unchanged)
    // ---------------------------------------------------------------------

    function totalLocked() external view returns (uint256);
    function totalActiveReceipts() external view returns (uint256);
    function accPerShare() external view returns (uint256);
    function pendingResidual() external view returns (uint256);
    function joiningReceipts() external view returns (uint256);
    function expiringReceipts(uint256 epoch) external view returns (uint256);
    function accAtEpoch(uint256 epoch) external view returns (uint256);

    // ---------------------------------------------------------------------
    // Eligibility state (raw; see GOVERNANCE_V3_DESIGN.md §7)
    // ---------------------------------------------------------------------

    function eligTotal() external view returns (uint256);
    function eligSlope() external view returns (uint256);
    function joinElig() external view returns (uint128 base, uint128 slope);
    function exitElig() external view returns (uint128 base, uint128 slope);
    function leaveElig(uint256 epoch) external view returns (uint128 base, uint128 slope);

    // ---------------------------------------------------------------------
    // Mutators
    // ---------------------------------------------------------------------

    function lock(uint256 amount, uint256 lockWeeks) external returns (uint256 positionId);
    function lockWithPermit(uint256 amount, uint256 lockWeeks, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external
        returns (uint256 positionId);
    function notifyDistribution(uint256 amount) external;
    function withdraw(uint256 positionId) external;
    function earlyWithdraw(uint256 positionId) external;
    function renew(uint256 positionId, uint256 newWeeks) external;
    /// @notice `epoch` = the voting week the claim is for; it must equal currentEpoch() when the
    ///         transaction lands, else ClaimWeekMismatch. `issuer` = the voting contract the claim is
    ///         for; it must equal voting() when the transaction lands, else VotingMismatch. Both are
    ///         read when the claim is signed (GOVERNANCE_V3_DESIGN.md §8.7).
    function claimBallots(
        uint256 epoch,
        IHANSVotingIssuer issuer,
        uint256[] calldata positionIds,
        uint8[] calldata choices
    ) external returns (uint256 total);
    function setVoting(IHANSVotingIssuer newVoting) external;

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    function previewSHans(uint256 amount, uint256 lockWeeks) external pure returns (uint256);
    function previewUnlockTime(uint256 lockWeeks) external view returns (uint256 unlockTime);
    function pendingDistribution(address user, uint256 positionId) external view returns (uint256);
    function currentState()
        external
        view
        returns (uint256 epoch, uint256 activeReceipts, uint256 joining, uint256 acc, uint256 carried);
    function positionCount(address user) external view returns (uint256);
    function positionsOf(address user) external view returns (Position[] memory);
    function getPosition(address user, uint256 positionId) external view returns (Position memory);
    function positionDetails(address user, uint256 positionId) external view returns (PositionDetails memory);
    function eligibilityOf(address user, uint256 positionId) external view returns (uint256);
    function projectedEligibleTotal(uint256 epoch) external view returns (uint256);
    function previewRenew(address user, uint256 positionId, uint256 newWeeks)
        external
        view
        returns (RenewPreview memory);
    function previewPenalty(address user, uint256 positionId) external view returns (uint256 penalty);
}
