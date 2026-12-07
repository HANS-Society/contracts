// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {StakedHANS} from "./StakedHANS.sol";

/**
 * @title HANS Staking v2 — lock HANS, receive sHANS stake receipts, earn while locked
 * @notice Escrow-with-receipt plus distributions that accrue in WEEKLY EPOCHS,
 *         and only while a position is locked.
 *
 *         EPOCHS: week e is [e * 1 weeks, (e + 1) * 1 weeks); boundaries fall on
 *         Thursday 00:00 UTC.
 *
 *         LOCK: 1-104 whole weeks; mints sHANS = amount * weeks / 104 (2 years =
 *         1:1). A lock placed during week L starts earning at the next boundary
 *         (week L + 1) and earns for exactly `weeks` whole weeks; it unlocks at
 *         the boundary that ends its last earning week:
 *             startTime  = (L + 1) * 1 weeks
 *             unlockTime = startTime + weeks * 1 weeks
 *         so the escrow is `weeks` weeks plus the rest of the week it was placed
 *         in — never shorter than the chosen duration (rounded UP to a boundary).
 *
 *         DISTRIBUTIONS: anyone may call notifyDistribution(amount). HANS
 *         arriving during week E (a notify, a merge-offer finalization, an early
 *         exit's penalty + forfeit) is credited in the same transaction, pro-rata
 *         by receipt, to exactly the positions ACTIVE in week E — started
 *         (startTime <= now) and not yet unlocked (now < unlockTime). A lock
 *         placed in the same transaction or week gets none of it; an unlocked
 *         position gets none of it and has left the denominator on its own at its
 *         unlock boundary (no keeper, no action by anyone).
 *
 *         CARRY: HANS that arrives while no position is active, or that is too
 *         small to move the accumulator, is carried (pendingResidual) — never
 *         cleared, never handed to whoever calls first. It is folded into the
 *         next distribution of the same week, or released at the first later
 *         week boundary at which at least one position is active, pro-rata to
 *         that whole cohort.
 *
 *         WITHDRAW: after unlockTime, withdraw() burns the receipt and pays the
 *         principal plus everything earned while active, fee-free.
 *
 *         EARLY EXIT: earlyWithdraw() before unlockTime burns the receipt,
 *         returns principal minus a 5% penalty and FORFEITS everything earned so
 *         far. The position leaves the denominator first, then the penalty +
 *         forfeit are distributed to the positions still locked and active (or
 *         carried to the next active cohort if there are none).
 *
 *         BOUNDED WORK: week boundaries are processed lazily by every mutator
 *         (or by anyone via checkpoint). No position can start or end more than
 *         EPOCH_HORIZON weeks after the last processed boundary, so catching up
 *         scans at most EPOCH_HORIZON boundaries however long the contract sat
 *         idle, and every view is exact without any transaction.
 *
 *         Deliberately ownerless and immutable: no admin, no pause, no upgrade,
 *         no tunable parameters. The sHANS token is deployed by this
 *         constructor, fixing mint/burn authority forever.
 *
 *         ASSUMPTIONS: `hans` must be a vanilla ERC-20 (no fees on transfer, no
 *         rebasing, no hooks) — HANSToken satisfies this. HANS sent to this
 *         contract by plain transfer (not via notifyDistribution) is stranded.
 *         Operationally, keep a protocol-owned position active at all times
 *         (from before the first merge offer can finalize), so HANS never
 *         arrives while no position is active and nothing is ever carried to
 *         a lone cohort.
 */
contract HANSStaking is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------------
    // Errors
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

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    /// @dev `unlockTime` is boundary-aligned; the position starts earning at
    ///      `unlockTime - lockWeeks * 1 weeks`.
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
    /// @notice `amount` HANS (new inflow plus any folded carry) was credited to
    ///         the positions active in the current week. Also emitted when a
    ///         carry is released at a week boundary. Up to
    ///         activeReceipts / 1e18 wei of it may remain as rounding dust.
    event Redistributed(uint256 amount);
    /// @notice `amount` HANS could not be credited now (no active position, or
    ///         too small to move the accumulator); the carry is now `carried`.
    event DistributionParked(uint256 amount, uint256 carried);

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    /// @dev Fields 1-4 and the 5-word shape are identical to v1, whose unused
    ///      field 5 (`uint256 accStart`) is replaced by `startTime`, so decoders
    ///      built for the v1 tuple keep decoding every element correctly.
    struct Position {
        uint128 hansAmount; // HANS locked (principal)
        uint128 sHansMinted; // sHANS receipt minted (burned again on any exit)
        uint64 unlockTime; // boundary-aligned: withdrawable from here; earning stops here
        bool withdrawn;
        uint64 startTime; // boundary-aligned: earning starts here (the boundary after the lock)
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
    }

    /// @notice The HANS token being locked (must be a vanilla ERC-20).
    IERC20 public immutable hans;

    /// @notice The stake-receipt token, deployed by and bound to this contract.
    StakedHANS public immutable sHans;

    uint256 public constant WEEK = 1 weeks;
    uint256 public constant MIN_LOCK_WEEKS = 1;
    uint256 public constant MAX_LOCK_WEEKS = 104; // 2 years
    /// @notice A lock joins at most 1 week and expires at most MAX_LOCK_WEEKS + 1
    ///         weeks after the boundary processed when it was placed, so no
    ///         boundary beyond lastEpoch + EPOCH_HORIZON can hold receipts.
    uint256 public constant EPOCH_HORIZON = MAX_LOCK_WEEKS + 1;
    uint256 public constant EARLY_EXIT_PENALTY_BPS = 500; // 5%
    uint256 private constant BPS = 10_000;
    uint256 private constant ACC_PRECISION = 1e18;

    /// @notice Total HANS principal currently escrowed.
    uint256 public totalLocked;

    /// @notice Receipts of ACTIVE positions (started, not unlocked, not exited)
    ///         as of `lastEpoch` — the distribution denominator. Use
    ///         currentState() for the value as of now.
    uint256 public totalActiveReceipts;

    /// @notice Cumulative distributions per active receipt unit, 1e18-scaled.
    uint256 public accPerShare;

    /// @notice The carry: HANS received while no position was active, or too
    ///         small to move the accumulator (see contract notice).
    uint256 public pendingResidual;

    /// @notice Last week boundary processed.
    uint256 public lastEpoch;

    /// @notice Receipts locked during week `lastEpoch`; they join the active set
    ///         at boundary lastEpoch + 1 (every lock first catches up to now).
    uint256 public joiningReceipts;

    /// @notice Receipts leaving the active set at boundary `epoch` (cleared once
    ///         that boundary is processed).
    mapping(uint256 epoch => uint256) public expiringReceipts;

    /// @notice accPerShare at boundary `epoch` (before any carry released
    ///         there), recorded for every boundary where receipts joined or
    ///         expired. A position earns receipt * (acc at unlock - acc at start).
    mapping(uint256 epoch => uint256) public accAtEpoch;

    mapping(address => Position[]) private _positions;

    // ---------------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------------

    constructor(IERC20 hans_) {
        if (address(hans_) == address(0)) revert ZeroAddress();
        hans = hans_;
        sHans = new StakedHANS();
        lastEpoch = block.timestamp / WEEK;
    }

    // ---------------------------------------------------------------------
    // Lock
    // ---------------------------------------------------------------------

    /// @notice Preview the sHANS minted for a given amount and duration.
    function previewSHans(uint256 amount, uint256 lockWeeks) public pure returns (uint256) {
        return (amount * lockWeeks) / MAX_LOCK_WEEKS;
    }

    /// @notice Unlock timestamp a lock of `lockWeeks` placed now would get.
    ///         It starts earning at `unlockTime - lockWeeks * 1 weeks`.
    function previewUnlockTime(uint256 lockWeeks) external view returns (uint256 unlockTime) {
        if (lockWeeks < MIN_LOCK_WEEKS || lockWeeks > MAX_LOCK_WEEKS) revert InvalidDuration();
        uint256 epoch = Math.max(lastEpoch, block.timestamp / WEEK);
        return (epoch + 1 + lockWeeks) * WEEK;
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
        uint256 unlockTime = unlockEpoch * WEEK;

        // Casts cannot truncate: amount <= type(uint128).max (checked above),
        // sMint <= amount, and both timestamps are < now + 106 weeks.
        positionId = _positions[msg.sender].length;
        _positions[msg.sender].push(
            Position({
                // forge-lint: disable-next-line(unsafe-typecast)
                hansAmount: uint128(amount),
                // forge-lint: disable-next-line(unsafe-typecast)
                sHansMinted: uint128(sMint),
                // forge-lint: disable-next-line(unsafe-typecast)
                unlockTime: uint64(unlockTime),
                withdrawn: false,
                // forge-lint: disable-next-line(unsafe-typecast)
                startTime: uint64(startEpoch * WEEK)
            })
        );
        totalLocked += amount;
        joiningReceipts += sMint;
        expiringReceipts[unlockEpoch] += sMint;

        emit Locked(msg.sender, positionId, amount, sMint, lockWeeks, unlockTime);

        hans.safeTransferFrom(msg.sender, address(this), amount);
        sHans.mint(msg.sender, sMint);
    }

    // ---------------------------------------------------------------------
    // Distributions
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

    /// @notice Distribution accrued by a position so far: what withdraw() pays
    ///         on top of the principal (after unlock) or what earlyWithdraw()
    ///         forfeits (before). Exact at any time — no checkpoint needed.
    function pendingDistribution(address user, uint256 positionId) public view returns (uint256) {
        Position storage p = _position(user, positionId);
        if (p.withdrawn) return 0;
        uint256 last = lastEpoch;
        Walk memory w = _walk(last, block.timestamp / WEEK);
        uint256 startEpoch = p.startTime / WEEK;
        if (startEpoch > w.epoch) return 0; // still joining: earns from its first boundary on
        uint256 unlockEpoch = p.unlockTime / WEEK;
        uint256 accStart = _accAt(startEpoch, last, w);
        uint256 accEnd = unlockEpoch <= w.epoch ? _accAt(unlockEpoch, last, w) : w.acc;
        return Math.mulDiv(p.sHansMinted, accEnd - accStart, ACC_PRECISION);
    }

    // ---------------------------------------------------------------------
    // Withdraw (natural, fee-free, pays accrued distributions)
    // ---------------------------------------------------------------------

    function withdraw(uint256 positionId) external nonReentrant {
        Position storage p = _position(msg.sender, positionId);
        if (p.withdrawn) revert AlreadyWithdrawn();
        if (block.timestamp < p.unlockTime) revert StillLocked();
        _checkpoint(type(uint256).max); // processes the unlock boundary

        uint256 amount = p.hansAmount;
        uint256 receipt = p.sHansMinted;
        // The receipt left the denominator at its unlock boundary; it earned
        // exactly the accumulator growth between its start and unlock.
        uint256 accrued =
            Math.mulDiv(receipt, accAtEpoch[p.unlockTime / WEEK] - accAtEpoch[p.startTime / WEEK], ACC_PRECISION);

        p.withdrawn = true;
        totalLocked -= amount;

        emit Withdrawn(msg.sender, positionId, amount, accrued, receipt);

        sHans.burnFrom(msg.sender, receipt); // reverts if caller no longer holds the receipt
        hans.safeTransfer(msg.sender, amount + accrued);
    }

    // ---------------------------------------------------------------------
    // Early exit (5% penalty, forfeits accrued distributions)
    // ---------------------------------------------------------------------

    /**
     * @notice Exit before unlockTime: burns the receipt, returns principal minus
     *         the 5% penalty, forfeits everything earned so far. Penalty +
     *         forfeit are distributed to the positions still locked and active
     *         (or carried to the next active cohort if none remain).
     */
    function earlyWithdraw(uint256 positionId) external nonReentrant {
        Position storage p = _position(msg.sender, positionId);
        if (p.withdrawn) revert AlreadyWithdrawn();
        if (block.timestamp >= p.unlockTime) revert LockExpired(); // use withdraw() — it is strictly better
        _checkpoint(type(uint256).max);

        uint256 amount = p.hansAmount;
        uint256 receipt = p.sHansMinted;
        uint256 startEpoch = p.startTime / WEEK;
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
        expiringReceipts[p.unlockTime / WEEK] -= receipt;

        uint256 penalty = (amount * EARLY_EXIT_PENALTY_BPS) / BPS;
        uint256 returned = amount - penalty;

        p.withdrawn = true;
        totalLocked -= amount;
        _distribute(penalty + forfeited);

        emit EarlyWithdrawn(msg.sender, positionId, returned, penalty, forfeited, receipt);

        sHans.burnFrom(msg.sender, receipt);
        hans.safeTransfer(msg.sender, returned);
    }

    // ---------------------------------------------------------------------
    // Week boundaries
    // ---------------------------------------------------------------------

    /**
     * @notice Process up to `maxEpochs` elapsed week boundaries. Every mutator
     *         already processes all of them (bounded by EPOCH_HORIZON), so this
     *         is only a permissionless way to split that work — e.g. to keep a
     *         weekly cadence or to make progress in chunks if gas costs ever
     *         change. The result does not depend on who calls it or how the
     *         work is split.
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
    function _checkpoint(uint256 maxEpochs) private {
        uint256 last = lastEpoch;
        uint256 target = block.timestamp / WEEK;
        if (target <= last) return;
        if (target - last > maxEpochs) target = last + maxEpochs;
        if (target == last) return;

        Walk memory w = _walk(last, target);
        uint256 busy = w.busy;
        for (uint256 e = last + 1; busy != 0; ++e) {
            if (busy & 1 != 0) {
                accAtEpoch[e] = w.releaseEpoch != 0 && e > w.releaseEpoch ? w.acc : w.accBefore;
                delete expiringReceipts[e];
            }
            busy >>= 1;
        }

        lastEpoch = target;
        totalActiveReceipts = w.active;
        joiningReceipts = w.joining;
        accPerShare = w.acc;
        pendingResidual = w.residual;
        if (w.released != 0) emit Redistributed(w.released);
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
     */
    function _walk(uint256 last, uint256 target) private view returns (Walk memory w) {
        w.epoch = last;
        w.active = totalActiveReceipts;
        w.joining = joiningReceipts;
        w.accBefore = accPerShare;
        w.acc = w.accBefore;
        w.residual = pendingResidual;
        if (target <= last) return w;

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
        }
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
    // Views
    // ---------------------------------------------------------------------

    /// @notice The current week index (week e starts at e * 1 weeks).
    function currentEpoch() external view returns (uint256) {
        return block.timestamp / WEEK;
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
        Walk memory w = _walk(lastEpoch, block.timestamp / WEEK);
        return (w.epoch, w.active, w.joining, w.acc, w.residual);
    }

    function positionCount(address user) external view returns (uint256) {
        return _positions[user].length;
    }

    function positionsOf(address user) external view returns (Position[] memory) {
        return _positions[user];
    }

    function getPosition(address user, uint256 positionId) external view returns (Position memory) {
        return _position(user, positionId);
    }

    function _position(address user, uint256 positionId) private view returns (Position storage) {
        Position[] storage list = _positions[user];
        if (positionId >= list.length) revert InvalidPosition();
        return list[positionId];
    }
}
