// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {StakedHANS} from "./StakedHANS.sol";
import {IHANSStakingV3, IHANSTreasurySource} from "./interfaces/IHANSStakingV3.sol";
import {IHANSVotingIssuer} from "./interfaces/IHANSVotingIssuer.sol";

/**
 * @title HANS Staking v3 — v2's lock / receipt / weekly-distribution engine, plus the
 *        governance layer of the merger-voting pilot
 * @notice Normative specification: docs/GOVERNANCE_V3_DESIGN.md ("the spec"; § numbers below).
 *
 *         KEPT FROM v2, BYTE-FOR-BYTE IN BEHAVIOUR (spec §2, ARCHITECTURE §2.2.1), with `WEEK`
 *         read as the deploy-time `EPOCH`:
 *           - LOCK: 1-104 whole weeks; sHANS = amount * weeks / 104 (2 years = 1:1). A lock placed
 *             during week L starts earning at boundary L + 1 and unlocks at L + 1 + weeks.
 *           - DISTRIBUTIONS: notifyDistribution credits, in the same transaction and pro-rata by
 *             receipt, exactly the positions active in the current week; the carry; the busy-mask
 *             walk, the expiry buckets, the accAtEpoch snapshots and the 105-boundary horizon.
 *           - WITHDRAW at maturity: principal + everything earned while active, fee-free.
 *           - EARLY EXIT: burns the receipt, forfeits everything earned, leaves the denominator
 *             BEFORE the penalty + forfeit are distributed (no self-payment).
 *         Every v2 statement below is unchanged except where a `v3:` comment says otherwise.
 *
 *         ADDED IN v3 (each marked `v3:` at its site):
 *           - Week length `EPOCH` is a constructor immutable (1 hour .. 1 week; exactly 1 week on
 *             every production chain, enforced by the deploy tooling, A8). `WEEK()` aliases it.
 *           - Early-exit penalty 10% -> 0, linear in time over the current term, on the principal
 *             (§6.5). Replaces v2's flat 5%.
 *           - Eligibility ramp 10% -> 100%: elig(b) = M + r * (w + 9 * (b - s)) (§6.3), and the
 *             exact weekly eligible total E (§7), constant within a week and recorded per week.
 *           - Mature renewal `renew` (same, shorter or longer term), retaining min(A, A') as fully
 *             eligible (§6.6, §8.6).
 *           - `claimBallots`: verify, set the voting hold and issue ballots through the bound
 *             voting contract, atomically (§8.7). A claim names its week and its voting contract,
 *             and is rejected once that week has closed or that contract has been replaced. The
 *             hold blocks early exit until the end of the claim week (§6.7).
 *           - Treasury exclusion: positions locked or renewed by HANS.treasury() are sticky
 *             excluded from E and from claims; they still earn distributions (§6.8).
 *           - `setVoting`: the one governance setting, timelock-only, cannot touch funds,
 *             positions, terms, holds or E (§8.9).
 *
 *         Deliberately ownerless otherwise: no pause, no upgrade, no tunable parameters. The sHANS
 *         token is deployed by this constructor (its first CREATE), fixing mint/burn authority.
 *
 *         ASSUMPTIONS (v2): `hans` is a vanilla ERC-20 (HANSToken) that exposes `treasury()`.
 *         HANS sent here by plain transfer is stranded. Keep a protocol-owned position active.
 */
contract HANSStakingV3 is IHANSStakingV3, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------------
    // Storage types
    // ---------------------------------------------------------------------

    /// @dev Two slots (spec §5.1). The external view is IHANSStakingV3.Position, v2's exact
    ///      5-word tuple of the CURRENT term; the three v3 fields share slot 1 with v2's.
    struct PositionData {
        uint128 hansAmount; // slot 0: P, principal (never changes)
        uint128 sHansMinted; // slot 0: A, allocation of the CURRENT term
        uint64 unlockTime; // slot 1: U = u * EPOCH of the current term
        bool withdrawn; // slot 1: closed: redeemed or early-exited (terminal)
        uint64 startTime; // slot 1: S = s * EPOCH of the current term
        bool excluded; // slot 1: v3: Treasury position (sticky, §6.8)
        uint8 prevWeeks; // slot 1: v3: weeks of the term completed before the last renewal; 0 = never renewed
        uint32 claimEpoch; // slot 1: v3: last week ballots were claimed (0 = never); hold until (claimEpoch+1)*EPOCH
    }

    /// @dev In-memory result of walking elapsed week boundaries (see _walk).
    struct Walk {
        uint256 epoch; // last boundary processed after the walk
        uint256 active; // totalActiveReceipts after the walk
        uint256 joining; // joiningReceipts after the walk
        uint256 accBefore; // accPerShare before the walk
        uint256 acc; // accPerShare after the walk
        uint256 residual; // pendingResidual after the walk
        uint256 released; // carry released during the walk
        uint256 releaseEpoch; // boundary at which it was released (0 = none)
        uint256 busy; // bit i set <=> boundary (first + i) had joins or expiries
        uint256 eligTotal; // v3: E(epoch) after the walk
        uint256 eligSlope; // v3: sum of 9r over the terms counted at `epoch` after the walk
    }

    // ---------------------------------------------------------------------
    // Constants and immutables
    // ---------------------------------------------------------------------

    /// @notice The HANS token being locked (must be a vanilla ERC-20 exposing treasury()).
    IERC20 public immutable hans;

    /// @notice The stake-receipt token, deployed by and bound to this contract.
    StakedHANS public immutable sHans;

    /// @notice v3: the only caller of setVoting (the HANS TimelockController).
    address public immutable timelock;

    /// @notice v3: week length in seconds (deploy-time; 604,800 on every production chain).
    ///         Week e is [e * EPOCH, (e + 1) * EPOCH).
    // forge-lint: disable-next-line(screaming-snake-case-immutable)
    uint256 public immutable EPOCH;

    uint256 public constant MIN_LOCK_WEEKS = 1;
    uint256 public constant MAX_LOCK_WEEKS = 104; // 2 years
    /// @notice A lock joins at most 1 week and expires at most MAX_LOCK_WEEKS + 1
    ///         weeks after the boundary processed when it was placed, so no
    ///         boundary beyond lastEpoch + EPOCH_HORIZON can hold receipts.
    uint256 public constant EPOCH_HORIZON = MAX_LOCK_WEEKS + 1;
    /// @notice v3: the early-exit penalty at or before a term's start (10%), falling linearly to 0
    ///         at its unlock (§6.5). Replaces v2's EARLY_EXIT_PENALTY_BPS = 500.
    uint256 public constant MAX_EARLY_EXIT_PENALTY_BPS = 1_000;
    /// @notice v3: most positions one claimBallots call may name (B10, gas safety).
    uint256 public constant MAX_CLAIM_POSITIONS = 50;
    /// @notice v3: bounds on EPOCH accepted by the constructor (§3.1).
    uint256 public constant MIN_EPOCH_LENGTH = 1 hours;
    uint256 public constant MAX_EPOCH_LENGTH = 1 weeks;
    uint256 private constant BPS = 10_000;
    uint256 private constant ACC_PRECISION = 1e18;

    // ---------------------------------------------------------------------
    // v2 distribution state (unchanged)
    // ---------------------------------------------------------------------

    /// @notice Total HANS principal currently escrowed.
    uint256 public totalLocked;

    /// @notice Receipts of ACTIVE positions (started, not unlocked, not exited)
    ///         as of `lastEpoch` — the distribution denominator. Use
    ///         currentState() for the value as of now.
    uint256 public totalActiveReceipts;

    /// @notice Cumulative distributions per active receipt unit, 1e18-scaled.
    uint256 public accPerShare;

    /// @notice The carry: HANS received while no position was active, or too
    ///         small to move the accumulator.
    uint256 public pendingResidual;

    /// @notice Last week boundary processed.
    uint256 public lastEpoch;

    /// @notice Receipts locked (or renewed) during week `lastEpoch`; they join the
    ///         active set at boundary lastEpoch + 1 (every lock first catches up to now).
    uint256 public joiningReceipts;

    /// @notice Receipts leaving the active set at boundary `epoch` (cleared once
    ///         that boundary is processed).
    mapping(uint256 epoch => uint256) public expiringReceipts;

    /// @notice accPerShare at boundary `epoch` (before any carry released
    ///         there), recorded for every boundary where receipts joined or
    ///         expired. A position earns receipt * (acc at unlock - acc at start).
    mapping(uint256 epoch => uint256) public accAtEpoch;

    mapping(address => PositionData[]) private _positions;

    // ---------------------------------------------------------------------
    // v3: eligibility state (spec §5.3, meaning in §7.2)
    // ---------------------------------------------------------------------

    /// @notice E(lastEpoch): the exact eligible total of the last processed week (§7.2).
    /// @dev Two full uint256 slots, never narrowed (§5.3, §18 Q15). E is a sum over many terms: it
    ///      can pass 2^128 while every bucket stays below it (the HANS supply is uncapped), and a
    ///      narrowing here would make every checkpoint, and so every mutator, revert (SEC-R1-02).
    uint256 public eligTotal;
    /// @notice Sum of 9r over the terms counted at lastEpoch, including terms exiting during it (§7.2).
    uint256 public eligSlope;
    /// @notice Terms starting at lastEpoch + 1: sum of (M + r w, 9r).
    EligDelta public joinElig;
    /// @notice Active terms early-exited during week lastEpoch, valued where they leave
    ///         (lastEpoch + 1): sum of (M + r (w + 9 (lastEpoch + 1 - s)), 9r).
    EligDelta public exitElig;
    /// @notice Non-excluded, non-exited terms maturing at `epoch`: sum of (M + 10 r w, 9r).
    mapping(uint256 epoch => EligDelta) public leaveElig;
    /// @notice E(epoch) + 1 for every week some transaction landed on (and the deploy week);
    ///         0 = not recorded. Written once, never changed.
    mapping(uint256 epoch => uint256) public eligibleAtPlusOne;

    /// @notice v3: the voting contract claimBallots issues through (timelock-replaceable, A4).
    IHANSVotingIssuer public voting;

    // ---------------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------------

    /// @param hans_          The HANS token (must expose treasury()).
    /// @param timelock_      The only caller of setVoting.
    /// @param initialVoting_ The (nonce-precomputed) HANSVoting address; may have no code yet.
    /// @param epochLength_   Week length in seconds, 1 hour .. 1 week (604,800 in production).
    constructor(IERC20 hans_, address timelock_, IHANSVotingIssuer initialVoting_, uint256 epochLength_) {
        if (address(hans_) == address(0) || timelock_ == address(0) || address(initialVoting_) == address(0)) {
            revert ZeroAddress();
        }
        if (epochLength_ < MIN_EPOCH_LENGTH || epochLength_ > MAX_EPOCH_LENGTH) {
            revert InvalidEpochLength(epochLength_);
        }
        // A token without treasury() reverts here, which is intended (§4.3 step 3).
        if (IHANSTreasurySource(address(hans_)).treasury() == address(0)) revert ZeroAddress();

        hans = hans_;
        sHans = new StakedHANS(); // the constructor's first CREATE: sHANS sits at this contract's nonce 1
        timelock = timelock_;
        EPOCH = epochLength_;

        uint256 deployEpoch = block.timestamp / epochLength_;
        lastEpoch = deployEpoch;
        eligibleAtPlusOne[deployEpoch] = 1; // E = 0 recorded for the deploy week
        emit EligibilityCheckpoint(deployEpoch, 0, 0);

        voting = initialVoting_;
        emit VotingSet(address(0), address(initialVoting_));
    }

    // ---------------------------------------------------------------------
    // Lock
    // ---------------------------------------------------------------------

    /// @notice Preview the sHANS minted for a given amount and duration.
    function previewSHans(uint256 amount, uint256 lockWeeks) public pure returns (uint256) {
        return (amount * lockWeeks) / MAX_LOCK_WEEKS;
    }

    /// @notice Unlock timestamp a lock of `lockWeeks` placed now would get.
    ///         It starts earning at `unlockTime - lockWeeks * EPOCH`.
    function previewUnlockTime(uint256 lockWeeks) external view returns (uint256 unlockTime) {
        if (lockWeeks < MIN_LOCK_WEEKS || lockWeeks > MAX_LOCK_WEEKS) revert InvalidDuration();
        uint256 epoch = Math.max(lastEpoch, block.timestamp / EPOCH);
        return (epoch + 1 + lockWeeks) * EPOCH;
    }

    /// @notice Lock `amount` HANS for `lockWeeks` whole weeks; mints sHANS.
    function lock(uint256 amount, uint256 lockWeeks) external nonReentrant returns (uint256 positionId) {
        return _lock(amount, lockWeeks);
    }

    /// @notice Single-transaction lock using EIP-2612 permit on HANS.
    /// @dev Fail-open permit: a front-run-consumed signature falls through to
    ///      the allowance check inside safeTransferFrom.
    function lockWithPermit(uint256 amount, uint256 lockWeeks, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external
        nonReentrant
        returns (uint256 positionId)
    {
        try IERC20Permit(address(hans)).permit(msg.sender, address(this), amount, deadline, v, r, s) {} catch {}
        return _lock(amount, lockWeeks);
    }

    function _lock(uint256 amount, uint256 lockWeeks) private returns (uint256 positionId) {
        if (amount == 0) revert ZeroAmount();
        if (lockWeeks < MIN_LOCK_WEEKS || lockWeeks > MAX_LOCK_WEEKS) revert InvalidDuration();
        if (amount > type(uint128).max) revert AmountTooLarge();

        uint256 sMint = previewSHans(amount, lockWeeks);
        if (sMint == 0) revert AmountTooSmall(); // dust that floors to zero receipt

        _checkpoint(type(uint256).max); // now lastEpoch >= current week: joins are for lastEpoch + 1
        uint256 startEpoch = lastEpoch + 1; // never the current week: no same-week capture
        uint256 unlockEpoch = startEpoch + lockWeeks; // exactly lockWeeks earning weeks
        uint256 unlockTime = unlockEpoch * EPOCH;
        // v3: Treasury exclusion (B4, §6.8): sticky flag, decided by who locks, at lock time.
        bool excluded = msg.sender == _treasury();

        // Casts cannot truncate: amount <= type(uint128).max (checked above),
        // sMint <= amount, and both timestamps are < now + 106 * EPOCH.
        positionId = _positions[msg.sender].length;
        _positions[msg.sender].push(
            PositionData({
                // forge-lint: disable-next-line(unsafe-typecast)
                hansAmount: uint128(amount),
                // forge-lint: disable-next-line(unsafe-typecast)
                sHansMinted: uint128(sMint),
                // forge-lint: disable-next-line(unsafe-typecast)
                unlockTime: uint64(unlockTime),
                withdrawn: false,
                // forge-lint: disable-next-line(unsafe-typecast)
                startTime: uint64(startEpoch * EPOCH),
                excluded: excluded,
                prevWeeks: 0,
                claimEpoch: 0
            })
        );
        totalLocked += amount;
        joiningReceipts += sMint;
        expiringReceipts[unlockEpoch] += sMint;
        // v3: §7.3 lock row (fresh term, M = 0): enters at s, leaves at u.
        if (!excluded) _joinTerm(0, sMint, lockWeeks, unlockEpoch);

        emit Locked(msg.sender, positionId, amount, sMint, lockWeeks, unlockTime);

        hans.safeTransferFrom(msg.sender, address(this), amount);
        sHans.mint(msg.sender, sMint);
    }

    // ---------------------------------------------------------------------
    // Distributions (v2, unchanged)
    // ---------------------------------------------------------------------

    /**
     * @notice Add HANS to distribute pro-rata (by receipt) across the positions
     *         active in the current week — carried to the next active cohort if
     *         there are none. Permissionless: the treasury, merge-offer
     *         finalizations and any future revenue source use this same door.
     */
    function notifyDistribution(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _checkpoint(type(uint256).max);
        _distribute(amount);
        emit DistributionAdded(msg.sender, amount);
        hans.safeTransferFrom(msg.sender, address(this), amount);
    }

    /// @dev Credits `amount` plus the carry to the positions active now, or
    ///      carries it all (nothing active, or too small to move the
    ///      accumulator). Callers have caught up to the current week.
    function _distribute(uint256 amount) private {
        uint256 total = amount + pendingResidual;
        if (total == 0) return;
        uint256 active = totalActiveReceipts;
        uint256 inc = active == 0 ? 0 : Math.mulDiv(total, ACC_PRECISION, active);
        if (inc == 0) {
            pendingResidual = total;
            emit DistributionParked(amount, total);
            return;
        }
        accPerShare += inc;
        pendingResidual = 0;
        emit Redistributed(total);
    }

    /// @notice Distribution accrued by the CURRENT term of a position so far: what
    ///         withdraw() pays on top of the principal (after unlock), what renew()
    ///         pays out (after unlock) or what earlyWithdraw() forfeits (before).
    ///         Exact at any time — no checkpoint needed.
    function pendingDistribution(address user, uint256 positionId) public view returns (uint256) {
        PositionData storage p = _position(user, positionId);
        if (p.withdrawn) return 0;
        uint256 last = lastEpoch;
        Walk memory w = _walk(last, block.timestamp / EPOCH);
        uint256 startEpoch = p.startTime / EPOCH;
        if (startEpoch > w.epoch) return 0; // still joining: earns from its first boundary on
        uint256 unlockEpoch = p.unlockTime / EPOCH;
        uint256 accStart = _accAt(startEpoch, last, w);
        uint256 accEnd = unlockEpoch <= w.epoch ? _accAt(unlockEpoch, last, w) : w.acc;
        return Math.mulDiv(p.sHansMinted, accEnd - accStart, ACC_PRECISION);
    }

    // ---------------------------------------------------------------------
    // Withdraw (natural, fee-free, pays accrued distributions)
    // ---------------------------------------------------------------------

    function withdraw(uint256 positionId) external nonReentrant {
        PositionData storage p = _position(msg.sender, positionId);
        if (p.withdrawn) revert AlreadyWithdrawn();
        if (block.timestamp < p.unlockTime) revert StillLocked();
        _requireNoHold(p); // v3: defence in depth; unreachable by the calendar (C3)
        _checkpoint(type(uint256).max); // processes the unlock boundary

        uint256 amount = p.hansAmount;
        uint256 receipt = p.sHansMinted;
        // The receipt left the denominator at its unlock boundary; it earned
        // exactly the accumulator growth between its start and unlock.
        uint256 accrued = _termPayout(p);

        p.withdrawn = true;
        totalLocked -= amount;
        // v3: no eligibility row: the term left E at its unlock boundary (§8.3).

        emit Withdrawn(msg.sender, positionId, amount, accrued, receipt);

        sHans.burnFrom(msg.sender, receipt); // reverts if caller no longer holds the receipt
        hans.safeTransfer(msg.sender, amount + accrued);
    }

    // ---------------------------------------------------------------------
    // Early exit (v3: 10% -> 0 linear penalty; forfeits accrued distributions)
    // ---------------------------------------------------------------------

    /**
     * @notice Exit before unlockTime: burns the receipt, returns principal minus
     *         the penalty (10% at or before the term's start, falling linearly to 0
     *         at its unlock), forfeits everything earned so far. Penalty + forfeit
     *         are distributed to the positions still locked and active (or carried
     *         to the next active cohort if none remain). Blocked while a voting hold
     *         is in force (VotingHold): paying cannot bypass it.
     */
    function earlyWithdraw(uint256 positionId) external nonReentrant {
        PositionData storage p = _position(msg.sender, positionId);
        if (p.withdrawn) revert AlreadyWithdrawn();
        if (block.timestamp >= p.unlockTime) revert LockExpired(); // use withdraw() — it is strictly better
        _requireNoHold(p); // v3: the hold blocks the only early route out (§6.7)
        _checkpoint(type(uint256).max);

        uint256 amount = p.hansAmount;
        uint256 receipt = p.sHansMinted;
        uint256 startEpoch = p.startTime / EPOCH;
        uint256 forfeited;
        if (startEpoch <= lastEpoch) {
            // Active: forfeit everything earned so far and leave the
            // denominator BEFORE redistributing — no self-payment.
            forfeited = Math.mulDiv(receipt, accPerShare - accAtEpoch[startEpoch], ACC_PRECISION);
            totalActiveReceipts -= receipt;
        } else {
            // Still joining (startEpoch == lastEpoch + 1): never earned anything.
            joiningReceipts -= receipt;
        }
        expiringReceipts[p.unlockTime / EPOCH] -= receipt;

        // v3: §7.3 early-exit rows (joining / active). E(current week) is unchanged (L3).
        if (!p.excluded) _exitTerm(p);

        // v3: 10% -> 0 linear on the principal (§6.5); replaces v2's flat 5%.
        uint256 penalty = _penalty(amount, p.startTime, p.unlockTime);
        uint256 returned = amount - penalty;

        p.withdrawn = true;
        totalLocked -= amount;
        _distribute(penalty + forfeited);

        emit EarlyWithdrawn(msg.sender, positionId, returned, penalty, forfeited, receipt);

        sHans.burnFrom(msg.sender, receipt);
        hans.safeTransfer(msg.sender, returned);
    }

    // ---------------------------------------------------------------------
    // v3: mature renewal (§8.6)
    // ---------------------------------------------------------------------

    /**
     * @notice Start a new term of `newWeeks` on a matured position, in place (same id, same
     *         principal). Pays the finished term's distributions now (B2), mints or burns the
     *         sHANS difference, and retains min(A, A') as fully eligible; only A' - A (if
     *         longer) ramps 10% -> 100%. The new term starts at the next boundary (never
     *         backdated) with a fresh 10% -> 0 penalty schedule. Not a deposit: emits
     *         TermCompleted then Renewed, never Locked. Shortening needs the sHANS difference
     *         in the wallet, as v2 exits do.
     */
    function renew(uint256 positionId, uint256 newWeeks) external nonReentrant {
        PositionData storage p = _position(msg.sender, positionId);
        if (p.withdrawn) revert AlreadyWithdrawn();
        if (block.timestamp < p.unlockTime) revert StillLocked();
        _requireNoHold(p); // defence in depth; unreachable by the calendar (C3)
        if (newWeeks < MIN_LOCK_WEEKS || newWeeks > MAX_LOCK_WEEKS) revert InvalidDuration();
        if (previewSHans(p.hansAmount, newWeeks) == 0) revert AmountTooSmall();
        _checkpoint(type(uint256).max); // boundary u is processed: the old term has left receipts and E

        uint256 oldAllocation = p.sHansMinted;
        uint256 oldWeeks = (p.unlockTime - p.startTime) / EPOCH;
        uint256 newStart = lastEpoch + 1;
        bool excluded = p.excluded || msg.sender == _treasury(); // sticky (B4)
        RenewPreview memory o = _renewOutcome(p, newWeeks, newStart, excluded);
        o.distributionPaid = _termPayout(p); // the finished term's distribution (B2)

        // "withdraw without transfer, then lock without transfer": principal stays escrowed.
        // Casts cannot truncate: allocation <= principal < 2^128, timestamps < now + 106 * EPOCH,
        // oldWeeks <= 104.
        // forge-lint: disable-next-line(unsafe-typecast)
        p.sHansMinted = uint128(o.allocation);
        // forge-lint: disable-next-line(unsafe-typecast)
        p.startTime = uint64(o.startTime);
        // forge-lint: disable-next-line(unsafe-typecast)
        p.unlockTime = uint64(o.unlockTime);
        // forge-lint: disable-next-line(unsafe-typecast)
        p.prevWeeks = uint8(oldWeeks);
        p.excluded = excluded;

        uint256 newUnlock = newStart + newWeeks;
        joiningReceipts += o.allocation;
        expiringReceipts[newUnlock] += o.allocation;
        // §7.3 renew row: the new term enters at s' with (M' + r' w', 9r') and leaves at u'.
        if (!excluded) _joinTerm(o.retained, o.allocation, newWeeks, newUnlock);

        emit TermCompleted(msg.sender, positionId, oldWeeks);
        emit Renewed(
            msg.sender,
            positionId,
            oldWeeks,
            newWeeks,
            oldAllocation,
            o.allocation,
            o.retained,
            o.distributionPaid,
            o.startTime,
            o.unlockTime
        );

        if (o.allocation > oldAllocation) sHans.mint(msg.sender, o.allocation - oldAllocation);
        else if (o.allocation < oldAllocation) sHans.burnFrom(msg.sender, oldAllocation - o.allocation);
        if (o.distributionPaid != 0) hans.safeTransfer(msg.sender, o.distributionPaid);
    }

    // ---------------------------------------------------------------------
    // v3: claim ballots (§8.7) — the only place a hold is set, the only call into voting
    // ---------------------------------------------------------------------

    /**
     * @notice Claim this week's ballots for whole positions of the caller and issue them through
     *         the bound voting contract, atomically. Each position contributes its snapshot
     *         eligibility at the current week's opening boundary, at most once per week, and is
     *         held (no early exit) until the end of the week, the common close of every proposal
     *         of the week. Any revert, including one inside voting.issue, rolls everything back.
     * @param epoch       The voting week the claim is for (currentEpoch() when it was signed). It
     *                    must be the week the transaction lands in, else ClaimWeekMismatch: a claim
     *                    executed at or after its week's close is rejected, never re-targeted.
     * @param issuer      The voting contract the claim is for (voting() when it was signed). It
     *                    must be the bound voting contract when the transaction lands, else
     *                    VotingMismatch: a claim overtaken by a setVoting is rejected, never
     *                    re-targeted onto the new contract's proposals.
     * @param positionIds 1..50 of the caller's position ids.
     * @param choices     Passed through untouched to issuer.issue (one per proposal of `epoch` in
     *                    `issuer`).
     * @return total      Ballots issued (> 0).
     */
    function claimBallots(
        uint256 epoch,
        IHANSVotingIssuer issuer,
        uint256[] calldata positionIds,
        uint8[] calldata choices
    ) external nonReentrant returns (uint256 total) {
        uint256 n = positionIds.length;
        if (n == 0 || n > MAX_CLAIM_POSITIONS) revert InvalidClaimSize(n);
        _checkpoint(type(uint256).max); // records E(k) if this is the week's first transaction
        uint256 k = lastEpoch;
        // The claim is bound to the week it was signed for (handover §5.2: "reject claims at or
        // after voting close"). `choices` are positional over that week's proposals, so a claim
        // mined late (a Safe or smart-wallet transaction executed after Thursday 00:00 UTC) must
        // fail, not cast its votes on the next week's proposals and set a hold nobody asked for.
        if (epoch != k) revert ClaimWeekMismatch(epoch, k);
        // ... and to the voting contract it was signed against (Stage 1 audit SEC-R2-01), for the
        // same reason: `choices` are positional over THAT contract's proposals of week k. setVoting
        // takes effect at once and the timelock's executor is open, so anyone can execute a Ready
        // replacement just before a pending claim. That claim must fail, not cast its votes on the
        // replacement's proposals and use up the position's claim for the week.
        if (address(issuer) != address(voting)) revert VotingMismatch(address(issuer), address(voting));
        uint32 k32 = SafeCast.toUint32(k);
        uint256 holdEnd = (k + 1) * EPOCH;

        PositionData[] storage list = _positions[msg.sender];
        for (uint256 i; i < n; ++i) {
            uint256 id = positionIds[i];
            if (id >= list.length) revert InvalidPosition();
            PositionData storage p = list[id];
            if (p.withdrawn) revert AlreadyWithdrawn();
            if (p.excluded) revert PositionExcluded(id);
            if (p.claimEpoch == k32) revert AlreadyClaimed(id); // also catches a duplicate id in the batch
            (uint256 s, uint256 u, uint256 retained, uint256 r) = _term(p);
            if (k < s || k >= u) revert NotActiveThisWeek(id);
            uint256 amount = retained + r * (u - s + 9 * (k - s)); // v(k), §6.3
            if (amount == 0) revert NothingToClaim(id);
            p.claimEpoch = k32; // the claim record AND the hold until (k + 1) * EPOCH
            total += amount;
            emit BallotsClaimed(msg.sender, id, k, amount, holdEnd);
        }

        issuer.issue(msg.sender, k, total, choices); // interaction last (issuer == voting, checked above)
    }

    // ---------------------------------------------------------------------
    // v3: the one governance setting (§8.9)
    // ---------------------------------------------------------------------

    /// @notice Change the voting contract claimBallots issues through. Timelock only. Cannot
    ///         touch funds, positions, terms, holds or E; claim records live here, so a change
    ///         mid-week cannot double-issue. A claim names the voting contract it was signed
    ///         against, so a change mid-week cannot re-target a pending claim either: it reverts
    ///         VotingMismatch and changes nothing (§8.9).
    function setVoting(IHANSVotingIssuer newVoting) external {
        if (msg.sender != timelock) revert OnlyTimelock();
        if (address(newVoting) == address(0)) revert ZeroAddress();
        emit VotingSet(address(voting), address(newVoting));
        voting = newVoting;
    }

    // ---------------------------------------------------------------------
    // Week boundaries
    // ---------------------------------------------------------------------

    /**
     * @notice Process up to `maxEpochs` elapsed week boundaries. Every mutator
     *         already processes all of them (bounded by EPOCH_HORIZON), so this
     *         is only a permissionless way to split that work. The result does not
     *         depend on who calls it or how the work is split. v3: every call that
     *         advances records E of the week it lands on.
     * @return epoch The last boundary processed after the call.
     */
    function checkpoint(uint256 maxEpochs) external nonReentrant returns (uint256 epoch) {
        _checkpoint(maxEpochs);
        return lastEpoch;
    }

    /// @dev Applies _walk: snapshots the accumulator at every boundary with
    ///      joins or expiries, clears processed expiry buckets, stores the new
    ///      totals. During a walk the accumulator moves at most once (the carry
    ///      release), so each snapshot is the value before or after it.
    ///      v3 (§7.4): also clears the processed leave buckets, stores the eligible
    ///      total and slope, empties the join/exit slots and records E(target).
    function _checkpoint(uint256 maxEpochs) private {
        uint256 last = lastEpoch;
        uint256 target = block.timestamp / EPOCH;
        if (target <= last) return;
        if (target - last > maxEpochs) target = last + maxEpochs;
        if (target == last) return;

        Walk memory w = _walk(last, target);
        uint256 busy = w.busy;
        for (uint256 e = last + 1; busy != 0; ++e) {
            if (busy & 1 != 0) {
                accAtEpoch[e] = w.releaseEpoch != 0 && e > w.releaseEpoch ? w.acc : w.accBefore;
                // v3: the leave bucket departs with the receipts. It can be non-zero only where
                // receipts expire (L1), so a join-only boundary skips the (cold) delete.
                if (expiringReceipts[e] != 0) delete leaveElig[e];
                delete expiringReceipts[e];
            }
            busy >>= 1;
        }

        lastEpoch = target;
        totalActiveReceipts = w.active;
        joiningReceipts = w.joining;
        accPerShare = w.acc;
        pendingResidual = w.residual;
        // v3: eligibility state as of `target` (§7.4 steps 2-3), stored in full (no narrowing).
        eligTotal = w.eligTotal;
        eligSlope = w.eligSlope;
        delete joinElig; // the joiners entered at last + 1
        delete exitElig; // the deferred exits left at last + 1
        eligibleAtPlusOne[target] = w.eligTotal + 1; // target > every earlier lastEpoch: written once
        if (w.released != 0) emit Redistributed(w.released);
        emit EligibilityCheckpoint(target, w.eligTotal, w.eligSlope); // v3
    }

    /**
     * @dev The boundary transition, shared by every mutator and every view.
     *      At each boundary e in (last, target] with joins or expiries:
     *        1. the snapshot accAtEpoch[e] is the accumulator here (applied by
     *           _checkpoint) — end of the positions expiring at e, start of the
     *           positions joining at e;
     *        2. active += joiners (boundary last + 1 only) - expiring[e];
     *        3. a carry is released to the cohort now active, if the
     *           increment is nonzero.
     *      Boundaries past last + EPOCH_HORIZON hold no receipts and are skipped.
     *
     *      v3 (§7.4, lines E0-E3): the eligible total T and slope sigma ride along. Every counted
     *      term ramps by its 9r per boundary (sigma); at last + 1 the joiners enter and the
     *      deferred exits leave; at a boundary where receipts expire, the terms maturing there
     *      leave at their affine value M + 10 r w (a non-zero leave bucket implies expiring
     *      receipts, Lemma L1, so the busy boundaries are exactly v2's). No v2 statement or its
     *      order changes.
     */
    function _walk(uint256 last, uint256 target) private view returns (Walk memory w) {
        w.epoch = last;
        w.active = totalActiveReceipts;
        w.joining = joiningReceipts;
        w.accBefore = accPerShare;
        w.acc = w.accBefore;
        w.residual = pendingResidual;
        // v3 (E0)
        w.eligTotal = eligTotal;
        w.eligSlope = eligSlope;
        if (target <= last) return w;

        // v3 (E1): boundary last + 1, unconditionally (exits can be pending with no receipts
        // busy there). Ramp one week, joiners enter at k = 0, deferred exits leave.
        EligDelta memory d = joinElig;
        w.eligTotal = w.eligTotal + w.eligSlope + d.base;
        w.eligSlope = w.eligSlope + d.slope;
        d = exitElig;
        w.eligTotal -= d.base;
        w.eligSlope -= d.slope;
        uint256 at = last + 1; // boundary T and sigma are expressed at

        uint256 end = Math.min(target, last + EPOCH_HORIZON);
        for (uint256 e = last + 1; e <= end; ++e) {
            uint256 joining = e == last + 1 ? w.joining : 0;
            uint256 expiring = expiringReceipts[e];
            if (joining == 0 && expiring == 0) continue;
            // forge-lint: disable-next-line(incorrect-shift)
            w.busy |= 1 << (e - last - 1); // bit index < EPOCH_HORIZON <= 255
            w.active = w.active + joining - expiring;
            if (w.residual != 0 && w.active != 0) {
                uint256 inc = Math.mulDiv(w.residual, ACC_PRECISION, w.active);
                if (inc != 0) {
                    w.acc += inc;
                    w.released = w.residual;
                    w.releaseEpoch = e;
                    w.residual = 0;
                }
            }
            // v3 (E2): leaveElig[e] can be non-zero only where receipts expire (L1).
            if (expiring != 0) {
                d = leaveElig[e];
                w.eligTotal += w.eligSlope * (e - at);
                at = e;
                w.eligTotal -= d.base;
                w.eligSlope -= d.slope;
            }
        }
        // v3 (E3): ramp to the target (sigma == 0 once past every term's unlock, §7.6).
        w.eligTotal += w.eligSlope * (target - at);
        w.joining = 0;
        w.epoch = target;
    }

    /// @dev Accumulator snapshot at boundary `e`, which is either processed
    ///      (stored) or within the walk `w` (before or after its release).
    function _accAt(uint256 e, uint256 last, Walk memory w) private view returns (uint256) {
        if (e <= last) return accAtEpoch[e];
        return w.releaseEpoch != 0 && e > w.releaseEpoch ? w.acc : w.accBefore;
    }

    // ---------------------------------------------------------------------
    // v3: eligibility and term internals
    // ---------------------------------------------------------------------

    /// @dev The current term of `p` (§6.2): start week s, unlock week u (w = u - s), retained
    ///      M = A(P, min(prevWeeks, w)) (= min of the allocations, exact: P never changes and
    ///      A(P, .) is non-decreasing) and the ramp unit r = floor((A - M) / (10 w)).
    function _term(PositionData storage p) private view returns (uint256 s, uint256 u, uint256 retained, uint256 r) {
        s = p.startTime / EPOCH;
        u = p.unlockTime / EPOCH;
        uint256 w = u - s;
        uint256 prev = p.prevWeeks;
        retained = prev == 0 ? 0 : previewSHans(p.hansAmount, Math.min(prev, w));
        r = (uint256(p.sHansMinted) - retained) / (10 * w);
    }

    /// @dev §6.3: the term's eligibility at boundary b, 0 if closed, excluded or not s <= b < u.
    function _eligibilityAt(PositionData storage p, uint256 b) private view returns (uint256) {
        if (p.withdrawn || p.excluded) return 0;
        (uint256 s, uint256 u, uint256 retained, uint256 r) = _term(p);
        if (b < s || b >= u) return 0;
        return retained + r * (u - s + 9 * (b - s));
    }

    /// @dev §7.3 lock / renew row for a non-excluded term starting at lastEpoch + 1 with
    ///      retained M, allocation A, length w and unlock week u:
    ///      joinElig += (M + r w, 9r); leaveElig[u] += (M + 10 r w, 9r).
    function _joinTerm(uint256 retained, uint256 allocation, uint256 w, uint256 u) private {
        uint256 r = (allocation - retained) / (10 * w);
        uint256 slope = 9 * r;
        _add(joinElig, retained + r * w, slope);
        _add(leaveElig[u], retained + 10 * r * w, slope);
    }

    /// @dev §7.3 early-exit rows, after the checkpoint (L = lastEpoch = current week):
    ///      always leaveElig[u] -= (M + 10 r w, 9r); then
    ///        joining (s = L + 1):  joinElig -= (M + r w, 9r);
    ///        active  (s <= L < u): exitElig += (M + r (w + 9 (L + 1 - s)), 9r), its value at
    ///                              L + 1 where it leaves. This one row covers L + 1 == u too
    ///                              (spec §7.3 and §18 Q1).
    function _exitTerm(PositionData storage p) private {
        (uint256 s, uint256 u, uint256 retained, uint256 r) = _term(p);
        uint256 w = u - s;
        uint256 slope = 9 * r;
        _sub(leaveElig[u], retained + 10 * r * w, slope);
        uint256 last = lastEpoch;
        if (s > last) {
            _sub(joinElig, retained + r * w, slope);
        } else {
            _add(exitElig, retained + r * (w + 9 * (last + 1 - s)), slope);
        }
    }

    /// @dev Bucket arithmetic in uint256, narrowed with SafeCast: it reverts rather than truncate.
    ///      Only the adding operation can hit it (a lock, renewal or early exit whose bucket would
    ///      pass 2^128 - 1, which needs a HANS supply above 2^128 wei), never the walk, which works
    ///      in uint256 and stores E and its slope in full (§5.3, SEC-R1-02).
    function _add(EligDelta storage d, uint256 base, uint256 slope) private {
        d.base = SafeCast.toUint128(d.base + base);
        d.slope = SafeCast.toUint128(d.slope + slope);
    }

    /// @dev Checked subtraction; the result is <= the stored uint128, so the cast is exact.
    function _sub(EligDelta storage d, uint256 base, uint256 slope) private {
        // forge-lint: disable-next-line(unsafe-typecast)
        d.base = uint128(d.base - base);
        // forge-lint: disable-next-line(unsafe-typecast)
        d.slope = uint128(d.slope - slope);
    }

    /// @dev §6.5: mulDiv(P, U - max(t, S), 10 (U - S)), written with the 10% constant
    ///      (x * 1000 / (y * 10000) is the same integer as x / (10 y)). Callers ensure t < U.
    function _penalty(uint256 amount, uint256 startTime, uint256 unlockTime) private view returns (uint256) {
        uint256 from = Math.max(block.timestamp, startTime);
        return Math.mulDiv(amount, (unlockTime - from) * MAX_EARLY_EXIT_PENALTY_BPS, (unlockTime - startTime) * BPS);
    }

    /// @dev The current term's full distribution once its unlock boundary is processed
    ///      (v2's withdraw formula).
    function _termPayout(PositionData storage p) private view returns (uint256) {
        return
            Math.mulDiv(
                p.sHansMinted, accAtEpoch[p.unlockTime / EPOCH] - accAtEpoch[p.startTime / EPOCH], ACC_PRECISION
            );
    }

    /// @dev §6.6: outcome of renewing `p` to `newWeeks` with the new term starting at week
    ///      `newStart` (distributionPaid is left to the caller).
    function _renewOutcome(PositionData storage p, uint256 newWeeks, uint256 newStart, bool excluded)
        private
        view
        returns (RenewPreview memory o)
    {
        uint256 amount = p.hansAmount;
        uint256 oldWeeks = (p.unlockTime - p.startTime) / EPOCH;
        o.allocation = previewSHans(amount, newWeeks);
        o.retained = previewSHans(amount, Math.min(oldWeeks, newWeeks)); // = min(A, A')
        o.rampUnit = (o.allocation - o.retained) / (10 * newWeeks);
        o.eligibleAtStart = excluded ? 0 : o.retained + o.rampUnit * newWeeks;
        // Both allocations are <= principal < 2^128: the int256 casts are exact.
        // forge-lint: disable-next-line(unsafe-typecast)
        o.sHansDelta = int256(o.allocation) - int256(uint256(p.sHansMinted));
        o.startTime = newStart * EPOCH;
        o.unlockTime = (newStart + newWeeks) * EPOCH;
    }

    /// @dev §6.7: a claim in week k holds the position until (k + 1) * EPOCH.
    function _requireNoHold(PositionData storage p) private view {
        uint256 holdEnd = _holdEnd(p.claimEpoch);
        if (block.timestamp < holdEnd) revert VotingHold(holdEnd);
    }

    /// @dev End of the hold set by the last claim; 0 if the position never claimed. claimEpoch == 0
    ///      means "never claimed" (§5.1): no claim can happen in week 0, because every term starts
    ///      at s >= 1. Testing the sentinel explicitly (rather than relying on EPOCH being in the
    ///      past) keeps chains whose clock starts inside week 0 (local test chains) hold-free too.
    function _holdEnd(uint256 claimEpoch) private view returns (uint256) {
        return claimEpoch == 0 ? 0 : (claimEpoch + 1) * EPOCH;
    }

    function _treasury() private view returns (address) {
        return IHANSTreasurySource(address(hans)).treasury();
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @notice v2-compatible alias of EPOCH (the LeftoverStream deploy probe reads WEEK()).
    function WEEK() external view returns (uint256) {
        return EPOCH;
    }

    /// @notice The current week index (week e starts at e * EPOCH).
    function currentEpoch() external view returns (uint256) {
        return block.timestamp / EPOCH;
    }

    /**
     * @notice The global accounting as of now, i.e. after every elapsed week
     *         boundary is processed — what the next transaction will see.
     * @return epoch          Current week index.
     * @return activeReceipts Receipts earning this week (the denominator).
     * @return joining        Receipts locked this week; they start earning at the next boundary.
     * @return acc            Accumulator, including any carry released at an elapsed boundary.
     * @return carried        HANS carried to the next active cohort.
     */
    function currentState()
        external
        view
        returns (uint256 epoch, uint256 activeReceipts, uint256 joining, uint256 acc, uint256 carried)
    {
        Walk memory w = _walk(lastEpoch, block.timestamp / EPOCH);
        return (w.epoch, w.active, w.joining, w.acc, w.residual);
    }

    function positionCount(address user) external view returns (uint256) {
        return _positions[user].length;
    }

    /// @notice v2's 5-word tuple per position, built from the CURRENT term (§9.1).
    function positionsOf(address user) external view returns (Position[] memory out) {
        PositionData[] storage list = _positions[user];
        out = new Position[](list.length);
        for (uint256 i; i < list.length; ++i) {
            out[i] = _tuple(list[i]);
        }
    }

    function getPosition(address user, uint256 positionId) external view returns (Position memory) {
        return _tuple(_position(user, positionId));
    }

    /// @notice Everything about one position (§9.2).
    function positionDetails(address user, uint256 positionId) external view returns (PositionDetails memory d) {
        PositionData storage p = _position(user, positionId);
        (uint256 s, uint256 u, uint256 retained, uint256 r) = _term(p);
        uint256 c = block.timestamp / EPOCH;
        d.hansAmount = p.hansAmount;
        d.allocation = p.sHansMinted;
        d.lockWeeks = u - s;
        d.startTime = p.startTime;
        d.unlockTime = p.unlockTime;
        d.prevWeeks = p.prevWeeks;
        d.retained = retained;
        d.ramping = d.allocation - retained;
        d.rampUnit = r;
        if (p.withdrawn) d.state = PositionState.Closed;
        else if (block.timestamp < d.startTime) d.state = PositionState.Joining;
        else if (block.timestamp < d.unlockTime) d.state = PositionState.Active;
        else d.state = PositionState.Matured;
        d.excluded = p.excluded;
        d.eligibleNow = _eligibilityAt(p, c);
        d.eligibleNextWeek = _eligibilityAt(p, c + 1);
        if (!p.withdrawn && !p.excluded) d.earned = block.timestamp >= d.unlockTime ? d.allocation : retained;
        d.penaltyNow = _previewPenalty(p);
        d.claimEpoch = p.claimEpoch;
        uint256 holdEnd = _holdEnd(d.claimEpoch);
        if (block.timestamp < holdEnd) d.holdUntil = holdEnd;
        d.pendingDistribution = pendingDistribution(user, positionId);
    }

    /// @notice Eligibility of the position's current term at the current week (§9.3): what
    ///         claimBallots would issue for it this week, whether or not it has claimed already.
    ///         0 if closed, excluded, joining or matured.
    function eligibilityOf(address user, uint256 positionId) external view returns (uint256) {
        return _eligibilityAt(_position(user, positionId), block.timestamp / EPOCH);
    }

    /// @notice E(current week), exact, with no transaction needed (§9.4).
    function eligibleTotal() external view returns (uint256) {
        return _walk(lastEpoch, block.timestamp / EPOCH).eligTotal;
    }

    /// @notice The recorded E(epoch); reverts EligibleTotalNotRecorded if none (§9.6).
    function eligibleAt(uint256 epoch) external view returns (uint256) {
        uint256 recorded = eligibleAtPlusOne[epoch];
        if (recorded == 0) revert EligibleTotalNotRecorded(epoch);
        return recorded - 1;
    }

    /// @notice E(epoch) if nobody acts before then (UI only, "projected"); reverts EpochInPast
    ///         for a past week (use eligibleAt) (§9.5).
    function projectedEligibleTotal(uint256 epoch) external view returns (uint256) {
        if (epoch < block.timestamp / EPOCH) revert EpochInPast(epoch);
        return _walk(lastEpoch, epoch).eligTotal;
    }

    /// @notice What renew(positionId, newWeeks) would do, as if renewed now, or in the maturity
    ///         week if not yet matured (§9.7).
    function previewRenew(address user, uint256 positionId, uint256 newWeeks)
        external
        view
        returns (RenewPreview memory o)
    {
        PositionData storage p = _position(user, positionId);
        if (p.withdrawn) revert AlreadyWithdrawn();
        if (newWeeks < MIN_LOCK_WEEKS || newWeeks > MAX_LOCK_WEEKS) revert InvalidDuration();
        if (previewSHans(p.hansAmount, newWeeks) == 0) revert AmountTooSmall();
        uint256 newStart = Math.max(block.timestamp / EPOCH, p.unlockTime / EPOCH) + 1;
        o = _renewOutcome(p, newWeeks, newStart, p.excluded || user == _treasury());
        o.distributionPaid = pendingDistribution(user, positionId);
    }

    /// @notice HANS an early exit would cost now (§6.5); 0 if closed or matured.
    function previewPenalty(address user, uint256 positionId) external view returns (uint256 penalty) {
        return _previewPenalty(_position(user, positionId));
    }

    function _previewPenalty(PositionData storage p) private view returns (uint256) {
        if (p.withdrawn || block.timestamp >= p.unlockTime) return 0;
        return _penalty(p.hansAmount, p.startTime, p.unlockTime);
    }

    function _tuple(PositionData storage p) private view returns (Position memory) {
        return Position({
            hansAmount: p.hansAmount,
            sHansMinted: p.sHansMinted,
            unlockTime: p.unlockTime,
            withdrawn: p.withdrawn,
            startTime: p.startTime
        });
    }

    function _position(address user, uint256 positionId) private view returns (PositionData storage) {
        PositionData[] storage list = _positions[user];
        if (positionId >= list.length) revert InvalidPosition();
        return list[positionId];
    }
}
