// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IStakingDistribution} from "./HANSMergeOffers.sol";

/// @notice The part of HANSStaking v2 this contract relies on.
interface IHANSStakingV2 {
    function hans() external view returns (IERC20);
    function sHans() external view returns (address);
    function notifyDistribution(uint256 amount) external;
    function currentState()
        external
        view
        returns (uint256 epoch, uint256 activeReceipts, uint256 joining, uint256 acc, uint256 carried);
}

/**
 * @title HANS Leftover Stream: merge-offer leftovers drip to stakers over 12 weekly releases
 * @notice Sits between HANSMergeOffers v2 and HANSStaking v2. The offers contract is deployed
 *         with this stream as its `staking` target, so `finalizeOffer` hands the leftover to
 *         `notifyDistribution` here instead of paying it to stakers in one block.
 *
 *         SCHEDULE. Every inflow A (a leftover, any other notify, or HANS sent here directly) is
 *         paid to HANSStaking.notifyDistribution in 12 equal slices of floor(A / 12) at the next
 *         12 releases; the remainder (A mod 12, under 12 wei) is added to the first of them.
 *         Inflows stream independently: a release pays the current slice of every inflow still
 *         streaming. Each slice is credited by HANSStaking v2 to the positions active in the week
 *         of the release, so a position shares in an inflow only for the weeks it stays locked.
 *
 *         RELEASES. At most one per staking week (Thursday 00:00 UTC). The first poke() of a
 *         week releases, and so does notifyDistribution when nothing was released yet that
 *         week. The release clock only advances on a real release: a week without a poke, or a
 *         week in which no staking position is active (the slice would otherwise sit in the
 *         staking carry and reach the next cohort in one lump), releases nothing and the
 *         schedule simply runs later. Nothing is ever paid out as a multi-week lump, and staking
 *         is never called with 0.
 *
 *         GUARANTEES. notifyDistribution never reverts for amount > 0 when the caller has
 *         approved and holds `amount` (the release it attempts is isolated in a self-call).
 *         Every HANS received is released eventually: HANS held == scheduled, and nothing is
 *         stranded (remainders ride along; direct transfers are swept into the schedule). All
 *         work is O(1): at most 12 rate buckets are live. No admin, pause, upgrade or parameter.
 *
 *         ASSUMPTIONS: HANS is a vanilla ERC-20 (HANSToken). The staking contract is HANSStaking
 *         v2, whose notifyDistribution does not revert for amount > 0.
 */
contract LeftoverStream is IStakingDistribution, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    error ZeroAddress();
    error ZeroAmount();
    error OnlySelf();

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    /// @notice `amount` HANS arrived from `from` and is scheduled over releases
    ///         [firstRelease, firstRelease + 12).
    event LeftoverReceived(address indexed from, uint256 amount, uint256 firstRelease);
    /// @notice HANS sent here directly was folded into the schedule like an inflow.
    event Swept(uint256 amount, uint256 firstRelease);
    /// @notice Release number `release` paid `amount` HANS to staking in week `epoch`.
    event Released(uint256 indexed release, uint256 indexed epoch, uint256 amount, uint256 remaining);
    /// @notice No staking position was active in `epoch`: nothing was released, the schedule waits.
    event ReleaseSkipped(uint256 indexed epoch, uint256 due);
    /// @notice The release attempted inside notifyDistribution failed; the funds wait for poke().
    event ReleaseDeferred(uint256 indexed epoch, bytes reason);

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    /// @notice HANSStaking's week length (its epochs are floor(timestamp / WEEK)).
    uint256 public constant WEEK = 1 weeks;
    /// @notice Number of weekly releases each inflow is spread over.
    uint256 public constant RELEASES = 12;

    /// @notice The staking contract every release is paid to.
    IHANSStakingV2 public immutable staking;
    /// @notice HANS (the staking contract's token), for IStakingDistribution.
    IERC20 public immutable override hans;
    /// @notice The staking contract's receipt token, for IStakingDistribution.
    address public immutable override sHans;

    /// @notice HANS scheduled and not yet released (equals this contract's HANS balance after
    ///         every call; a direct transfer is added at the next call).
    uint256 public remaining;
    /// @notice Sum of the current slice of every inflow still streaming (excluding `dust`).
    uint256 public rate;
    /// @notice Remainders (under 12 wei per inflow) paid with the next release.
    uint256 public dust;
    /// @notice Releases made so far; the next release has this index.
    uint256 public releaseCount;
    /// @notice First staking week in which the next release may happen.
    uint256 public nextReleaseEpoch;
    uint256 public totalReceived;
    uint256 public totalReleased;
    /// @notice How much `rate` falls when the release clock reaches index k (an inflow
    ///         scheduled at clock c ends after release c + 11). Live only for k in
    ///         (releaseCount, releaseCount + 12].
    mapping(uint256 releaseIndex => uint256) public rateDropAt;

    // ---------------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------------

    constructor(IHANSStakingV2 staking_) {
        if (address(staking_) == address(0)) revert ZeroAddress();
        IERC20 hans_ = staking_.hans();
        address sHans_ = staking_.sHans();
        if (address(hans_) == address(0) || sHans_ == address(0)) revert ZeroAddress();
        staking = staking_;
        hans = hans_;
        sHans = sHans_;
    }

    // ---------------------------------------------------------------------
    // Inflows
    // ---------------------------------------------------------------------

    /**
     * @notice Pull `amount` HANS from the caller and stream it to stakers over the next 12
     *         releases. Permissionless: HANSMergeOffers.finalizeOffer calls it with each
     *         leftover. Also attempts this week's release, without ever letting that attempt
     *         revert the inflow.
     */
    function notifyDistribution(uint256 amount) external override nonReentrant {
        if (amount == 0) revert ZeroAmount();
        uint256 balanceBefore = _sweep();
        hans.safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = hans.balanceOf(address(this)) - balanceBefore;
        if (received != 0) {
            emit LeftoverReceived(msg.sender, received, releaseCount);
            _schedule(received);
        }
        try this.releaseFromSelf() {}
        catch (bytes memory reason) {
            emit ReleaseDeferred(block.timestamp / WEEK, reason);
        }
    }

    // ---------------------------------------------------------------------
    // Releases
    // ---------------------------------------------------------------------

    /**
     * @notice Release this week's slice to staking if it is due: nothing released yet this
     *         week, something scheduled, and at least one staking position active. Permissionless;
     *         a weekly keeper suffices. Returns the amount released (0 if nothing was due).
     */
    function poke() external nonReentrant returns (uint256 released) {
        _sweep();
        return _release();
    }

    /// @notice The isolated release attempted inside notifyDistribution. Only this contract may
    ///         call it; if it reverts, all of its effects roll back and the inflow still succeeds.
    function releaseFromSelf() external returns (uint256 released) {
        if (msg.sender != address(this)) revert OnlySelf();
        return _release();
    }

    function _release() private returns (uint256 amount) {
        uint256 epoch = block.timestamp / WEEK;
        if (epoch < nextReleaseEpoch) return 0; // this week's release already happened
        amount = rate + dust;
        if (amount == 0) return 0; // nothing scheduled: never notify staking with 0
        (, uint256 active,,,) = staking.currentState();
        if (active == 0) {
            // Nobody would receive it this week: staking would carry it into a lump for the
            // next cohort. Wait instead; the clock does not advance.
            emit ReleaseSkipped(epoch, amount);
            return 0;
        }

        uint256 index = releaseCount;
        releaseCount = index + 1;
        rate -= rateDropAt[index + 1]; // inflows whose 12th slice was `index` stop here
        delete rateDropAt[index + 1];
        dust = 0;
        remaining -= amount;
        totalReleased += amount;
        nextReleaseEpoch = epoch + 1;
        emit Released(index, epoch, amount, remaining);

        hans.forceApprove(address(staking), amount);
        staking.notifyDistribution(amount);
    }

    /// @dev Folds HANS sent here directly (not through notifyDistribution) into the schedule.
    ///      Returns the balance, which equals `remaining` afterwards.
    function _sweep() private returns (uint256 balance) {
        balance = hans.balanceOf(address(this));
        uint256 scheduled = remaining;
        if (balance > scheduled) {
            uint256 extra = balance - scheduled;
            emit Swept(extra, releaseCount);
            _schedule(extra);
        }
    }

    /// @dev Spreads `amount` over releases [releaseCount, releaseCount + 12).
    function _schedule(uint256 amount) private {
        uint256 slice = amount / RELEASES;
        dust += amount - slice * RELEASES;
        if (slice != 0) {
            rate += slice;
            rateDropAt[releaseCount + RELEASES] += slice;
        }
        remaining += amount;
        totalReceived += amount;
    }

    // ---------------------------------------------------------------------
    // Views (exact: they include HANS sent here directly and not yet swept)
    // ---------------------------------------------------------------------

    /// @notice All HANS this stream will still pay to stakers.
    function undistributed() external view returns (uint256) {
        return hans.balanceOf(address(this));
    }

    /**
     * @notice The next release.
     * @return epoch  First staking week in which it can happen (it happens on the first poke from then on).
     * @return amount What it will pay, unless another inflow arrives first.
     * @return due    True if a poke now would release it (week reached, something scheduled,
     *                and at least one staking position active).
     */
    function nextRelease() external view returns (uint256 epoch, uint256 amount, bool due) {
        (uint256 extraSlice, uint256 extraDust) = _unswept();
        epoch = nextReleaseEpoch;
        uint256 nowEpoch = block.timestamp / WEEK;
        if (epoch < nowEpoch) epoch = nowEpoch;
        amount = rate + extraSlice + dust + extraDust;
        if (amount != 0 && block.timestamp / WEEK >= nextReleaseEpoch) {
            (, uint256 active,,,) = staking.currentState();
            due = active != 0;
        }
    }

    /// @notice The amounts of the upcoming releases, in order, assuming no new inflow.
    ///         Its length is the number of releases left (at most 12).
    function schedule() public view returns (uint256[] memory amounts) {
        (uint256 extraSlice, uint256 extraDust) = _unswept();
        uint256 c = releaseCount;
        uint256 r = rate + extraSlice;
        uint256[] memory buf = new uint256[](RELEASES);
        uint256 n;
        for (uint256 k = 0; k < RELEASES; ++k) {
            uint256 amount = r + (k == 0 ? dust + extraDust : 0);
            if (amount != 0) n = k + 1;
            buf[k] = amount;
            r -= rateDropAt[c + k + 1] + (k + 1 == RELEASES ? extraSlice : 0);
        }
        amounts = new uint256[](n);
        for (uint256 k = 0; k < n; ++k) {
            amounts[k] = buf[k];
        }
    }

    /// @notice Number of releases left (assuming no new inflow), at most 12.
    function releasesLeft() external view returns (uint256) {
        return schedule().length;
    }

    /// @dev Slice and remainder of HANS sent here directly and not yet swept.
    function _unswept() private view returns (uint256 slice, uint256 remainder) {
        uint256 balance = hans.balanceOf(address(this));
        if (balance > remaining) {
            uint256 extra = balance - remaining;
            slice = extra / RELEASES;
            remainder = extra - slice * RELEASES;
        }
    }
}
