// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice The part of a leftover target this contract relies on. HANSStaking and the
///         LeftoverStream (which the deployment uses: it drips leftovers to HANSStaking over 12
///         weekly releases) both implement it; nothing else about the target is assumed here.
interface IStakingDistribution {
    function hans() external view returns (IERC20);
    function sHans() external view returns (address);
    function notifyDistribution(uint256 amount) external;
}

/// @notice The part of HANSToken this contract relies on: the governed treasury address.
interface IHANSTreasury {
    function treasury() external view returns (address);
}

/**
 * @title HANS Merge Offers v2: fixed-rate, fixed-window merger swaps. Swapped-in tokens are retired.
 * @notice The HANS "merger machine" primitive. The HANS treasury pre-funds an offer: a fixed
 *         amount of HANS against the expected supply of an old project token (or UBAI), open
 *         for a fixed window of 1 to 365 days. Anyone may swap at the preset rate
 *
 *             hansOut = floor(oldReceived * hansTotal / oldExpected)
 *
 *         where `oldReceived` is what this contract actually received. When the window closes,
 *         anyone may finalize the offer: leftover HANS goes to the `staking` target's
 *         notifyDistribution. The deployment's target is the LeftoverStream, so leftovers drip to
 *         HANSStaking stakers over 12 weekly releases (founder decision 30 Sep 2026;
 *         LEFTOVER_STREAM_DESIGN.md).
 *
 *         GUARANTEED BY THIS CODE
 *           1. Retirement. Every old token a swapper pays moves INTO this contract and stays
 *              here forever. No function moves, approves or burns a non-HANS token, and
 *              `Offer.retired` counts what each offer retired. Swapped-in tokens can therefore
 *              never be recycled into this or any other offer, by anyone, the treasury included,
 *              provided the old token gives nobody power to move this contract's balance (no
 *              operator, forced-transfer, clawback or recover function; see residual c and the
 *              pre-offer checklist in OFFERS_V2_DESIGN.md).
 *           2. Escrow. An offer's HANS can only (a) go to a swapper at the fixed rate, or
 *              (b) go to the `staking` target's notifyDistribution after the window closes (the
 *              LeftoverStream, which pays it to HANSStaking in 12 weekly slices). There is no
 *              cancel, rate change, top-up, withdrawal, admin, pause or upgrade.
 *           3. No native-ETH offers. Nothing is payable, and `oldToken` must be a contract.
 *           4. The treasury cannot swap. `swap` reverts when called by the live HANS treasury.
 *           5. Offer creation follows HANS governance. Only `HANSToken.treasury()`, the address
 *              the 72-hour timelock (plus guardian veto) controls, may create offers, and
 *              creating one only moves the caller's own HANS in. When governance rotates the
 *              treasury, this power moves with it; a rotated-out Safe loses it immediately.
 *
 *         RESIDUAL TRUST (cannot be enforced in code; every case is public and monitorable)
 *           a. Treasury-held old tokens. The treasury cannot swap itself, but it can transfer
 *              old tokens it holds to another address that swaps. That turns treasury holdings
 *              into escrowed HANS at the offer rate. It is bounded by holdings x rate, retires
 *              the tokens forever, and shows on-chain as a transfer out of the treasury first.
 *              Operating rule: retire treasury-held old tokens (send them to this contract)
 *              BEFORE creating the offer, and size `oldExpected` to the circulating remainder.
 *           b. UBAI offers are open to every holder. The treasury issues UBAI and holds its
 *              undistributed genesis, so route (a) lets it empty an open UBAI offer through a
 *              helper. Anyone holding the UBAI distributor's hot key can do the same with that
 *              float. Both show as a UBAI transfer out of a published, monitored address followed
 *              by a swap. Founder decision (30 Sep 2026): UBAI offers stay open, the treasury
 *              and distributor addresses are public and monitored, and the distributor float
 *              stays small.
 *           c. The old token's own powers. Whoever controls the old token controls its offer: a
 *              live mint, an upgradeable implementation, a blocklist or pause, or a token that
 *              lies in `balanceOf` or rebases can drain or freeze it. So can a token whose
 *              operators or admins can move holders' balances (ERC-777 default operators, a
 *              forced-transfer, clawback or recover function): they can pull retired tokens back
 *              out and swap them again. A token that pays holder rewards or reflections in itself
 *              credits the retired piles, and a transfer hook or auto-claim can credit this
 *              contract during a swap (the swapper is then paid for it, or every swap reverts
 *              ReceivedMoreThanSent and the offer freezes). Balance-delta intake only stops the
 *              simplest cases: a `transferFrom` that moves nothing pays nothing, a fee-on-transfer
 *              token pays for what arrived, and more arriving than was sent is refused. Every old
 *              token must pass the pre-offer checklist (OFFERS_V2_DESIGN.md) before `createOffer`.
 *           d. HANS governance. `HANSToken.treasury()` is changed only through the timelock
 *              (72h + guardian veto). A hostile rotation would also move offer creation, which
 *              can only escrow the caller's own HANS.
 *           e. The leftover target. `finalizeOffer` relies on the target's
 *              notifyDistribution(amount) not reverting for amount > 0. The LeftoverStream never
 *              reverts for amount > 0 (its weekly release is isolated), and HANSStaking v2 does not
 *              either. Who receives the leftover is the target's business, not this contract's.
 *
 *         NOTES
 *           - No partial fills: a swap whose payout would exceed what remains reverts. Read
 *             `maxOldTokenIn` again just before signing.
 *           - `previewHansOut` and `maxOldTokenIn` are exact for plain ERC-20 tokens and upper
 *             bounds for fee-on-transfer tokens. They return 0 whenever the offer's state or the
 *             amount would make a swap revert (closed, finalized, zero, dust, over the
 *             remainder). A view cannot see the caller (the treasury always reverts), its
 *             balance or allowance, or how the old token behaves on transfer.
 *           - The views are not reentrancy-guarded: during an old token's transfer callback they
 *             show the pre-swap state.
 *           - HANS or old tokens sent here directly (not through createOffer/swap) are not
 *             credited to any offer and stay here forever. ETH can only arrive by force
 *             (selfdestruct/coinbase) and also stays forever.
 *           - On Robinhood Chain (Arbitrum Orbit) block timestamps may drift from wall-clock
 *             time, so treat window edges there as approximate.
 */
contract HANSMergeOffers is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    error ZeroAddress();
    error ZeroAmount();
    error OnlyTreasury();
    error TreasuryCannotSwap();
    error InvalidOldToken();
    error InvalidOldExpected();
    error InvalidDuration();
    error UnknownOffer();
    error OfferClosed();
    error OfferStillOpen();
    error AlreadyFinalized();
    error NothingReceived();
    error ReceivedMoreThanSent();
    error AmountTooSmall();
    error ExceedsRemaining();
    error EscrowMismatch();

    // ---------------------------------------------------------------------
    // Events (signatures unchanged from v1)
    // ---------------------------------------------------------------------

    event OfferCreated(
        uint256 indexed offerId, address indexed oldToken, uint256 hansTotal, uint256 oldExpected, uint256 endTime
    );

    /// @param oldAmountIn Old-token units that actually arrived and were retired (for a plain
    ///                    ERC-20 this equals the amount the swapper asked to send).
    event Swapped(uint256 indexed offerId, address indexed user, uint256 oldAmountIn, uint256 hansOut);

    event OfferFinalized(uint256 indexed offerId, uint256 leftoverDistributed);

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    /// @dev Field order is the v1 order with `retired` appended, so v1 decoders still read the
    ///      first six fields correctly.
    struct Offer {
        address oldToken; // ERC-20 being retired (never address(0): there are no native offers)
        uint96 endTime; // swaps allowed while block.timestamp < endTime
        uint256 hansTotal; // HANS escrowed at creation (fixes the rate)
        uint256 hansRemaining; // HANS still swappable; 0 after finalization
        uint256 oldExpected; // raw old-token amount the rate is quoted against
        bool finalized;
        uint256 retired; // raw old-token units retired through this offer, held here forever
    }

    /// @notice The HANS token (taken from the staking contract, so both always agree).
    IERC20 public immutable hans;

    /// @notice The leftover target: receives leftover HANS at finalization. In the deployment it
    ///         is the LeftoverStream, which drips it to HANSStaking over 12 weekly releases.
    IStakingDistribution public immutable staking;

    uint256 public constant MIN_DURATION = 1 days;
    uint256 public constant MAX_DURATION = 365 days;

    Offer[] private _offers;

    // ---------------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------------

    constructor(IStakingDistribution staking_) {
        if (address(staking_) == address(0)) revert ZeroAddress();
        IERC20 hans_ = staking_.hans();
        if (address(hans_) == address(0) || staking_.sHans() == address(0)) revert ZeroAddress();
        // Offer-creation authority is read from the token on every call; it must exist now.
        if (IHANSTreasury(address(hans_)).treasury() == address(0)) revert ZeroAddress();
        staking = staking_;
        hans = hans_;
    }

    // ---------------------------------------------------------------------
    // Authority
    // ---------------------------------------------------------------------

    /// @notice The only address allowed to create offers, and the one address that may not
    ///         swap: the HANS token's live, timelock-governed treasury.
    function treasury() public view returns (address) {
        return IHANSTreasury(address(hans)).treasury();
    }

    // ---------------------------------------------------------------------
    // Offer creation (treasury only)
    // ---------------------------------------------------------------------

    /**
     * @notice Open a merge offer: escrow `hansAmount` HANS against `oldExpected` raw units of
     *         `oldToken` for `duration` seconds. The rate is fixed forever at
     *         hansAmount / oldExpected.
     * @dev `oldExpected` must be at least one whole old token (10**decimals) and at most the
     *      old token's current totalSupply. This refuses the classic unit mistake (6-decimal
     *      units typed for an 18-decimal token), which would otherwise let dust claim the whole
     *      escrow. It is a backstop, not a substitute for the pre-offer checklist.
     *      The old token must implement decimals() returning a uint8 (ERC-20 makes it
     *      optional): a token without it cannot be offered (InvalidOldToken), decimals above 77
     *      make 10**decimals exceed any supply (InvalidOldExpected), and a decimals() that
     *      returns a value wider than uint8 reverts with empty data.
     */
    function createOffer(address oldToken, uint256 hansAmount, uint256 oldExpected, uint256 duration)
        external
        nonReentrant
        returns (uint256 offerId)
    {
        if (msg.sender != treasury()) revert OnlyTreasury();
        if (hansAmount == 0 || oldExpected == 0) revert ZeroAmount();
        if (duration < MIN_DURATION || duration > MAX_DURATION) revert InvalidDuration();
        if (
            oldToken.code.length == 0 // no code: a typo or an EOA. Also rejects address(0), so no native offers.
                || oldToken == address(hans) || oldToken == staking.sHans() || oldToken == address(staking)
                || oldToken == address(this)
        ) revert InvalidOldToken();
        _checkOldExpected(oldToken, oldExpected);

        uint256 endTime = block.timestamp + duration;
        offerId = _offers.length;
        _offers.push(
            Offer({
                oldToken: oldToken,
                endTime: uint96(endTime),
                hansTotal: hansAmount,
                hansRemaining: hansAmount,
                oldExpected: oldExpected,
                finalized: false,
                retired: 0
            })
        );

        emit OfferCreated(offerId, oldToken, hansAmount, oldExpected, endTime);

        // Escrow conservation (contract HANS == sum of hansRemaining) must hold exactly.
        uint256 balanceBefore = hans.balanceOf(address(this));
        hans.safeTransferFrom(msg.sender, address(this), hansAmount);
        if (hans.balanceOf(address(this)) != balanceBefore + hansAmount) revert EscrowMismatch();
    }

    /// @dev The old token must answer totalSupply() and decimals(), and `oldExpected` must lie in
    ///      [10**decimals, totalSupply].
    function _checkOldExpected(address oldToken, uint256 oldExpected) private view {
        uint256 supply;
        uint8 decimals_;
        try IERC20(oldToken).totalSupply() returns (uint256 s) {
            supply = s;
        } catch {
            revert InvalidOldToken();
        }
        try IERC20Metadata(oldToken).decimals() returns (uint8 d) {
            decimals_ = d;
        } catch {
            revert InvalidOldToken();
        }
        // 10**77 is the largest power of ten below 2**256.
        if (decimals_ > 77 || oldExpected < 10 ** decimals_ || oldExpected > supply) revert InvalidOldExpected();
    }

    // ---------------------------------------------------------------------
    // Quotes (exact for plain ERC-20s; 0 whenever a swap would revert)
    // ---------------------------------------------------------------------

    /**
     * @notice HANS a swap of `oldAmountIn` would pay right now, or 0 if that swap would revert
     *         (offer closed or finalized, zero or dust input, or more than what remains).
     * @dev Assumes the full `oldAmountIn` arrives. For a fee-on-transfer token the actual
     *      payout is lower. The treasury's own swaps revert regardless of this quote.
     */
    function previewHansOut(uint256 offerId, uint256 oldAmountIn) external view returns (uint256) {
        Offer storage o = _offer(offerId);
        if (oldAmountIn == 0 || o.finalized || block.timestamp >= o.endTime) return 0;
        uint256 total = o.hansTotal;
        uint256 expected = o.oldExpected;
        // Compare first: the payout of anything above this bound exceeds what remains (and could
        // overflow), so the swap would revert.
        if (oldAmountIn > _largestAcceptedInput(o.hansRemaining, total, expected)) return 0;
        return Math.mulDiv(oldAmountIn, total, expected);
    }

    /**
     * @notice The input that takes the most HANS this offer can still pay: the smallest
     *         `oldAmountIn` whose payout equals the largest payout that still fits in what
     *         remains. Returns 0 when nothing can be swapped (closed, finalized, empty, or only
     *         dust left that no input can claim; that dust goes to stakers at finalization).
     * @dev Sending more than this (within rounding slack) pays nothing extra; sending more than
     *      the slack reverts with ExceedsRemaining. Overflow-free for every hansRemaining below
     *      2**256 - 1. At exactly 2**256 - 1 (the whole uint256 range of HANS escrowed in one
     *      offer; unreachable) `remaining + 1` overflows and this view, previewHansOut and swap
     *      revert with a panic.
     */
    function maxOldTokenIn(uint256 offerId) external view returns (uint256) {
        Offer storage o = _offer(offerId);
        if (o.finalized || block.timestamp >= o.endTime || o.hansRemaining == 0) return 0;
        uint256 total = o.hansTotal;
        uint256 expected = o.oldExpected;
        // Largest payout reachable without exceeding what remains, then the cheapest input for it.
        uint256 bestOut = Math.mulDiv(_largestAcceptedInput(o.hansRemaining, total, expected), total, expected);
        if (bestOut == 0) return 0;
        return Math.mulDiv(bestOut, expected, total, Math.Rounding.Ceil);
    }

    /// @dev Largest x with floor(x * total / expected) <= remaining, i.e.
    ///      ceil((remaining + 1) * expected / total) - 1, saturating at type(uint256).max.
    function _largestAcceptedInput(uint256 remaining, uint256 total, uint256 expected) private pure returns (uint256) {
        (uint256 high,) = Math.mul512(remaining + 1, expected);
        if (high >= total) return type(uint256).max; // quotient >= 2**256: every uint256 input fits
        uint256 q = Math.mulDiv(remaining + 1, expected, total);
        return mulmod(remaining + 1, expected, total) == 0 ? q - 1 : q;
    }

    // ---------------------------------------------------------------------
    // Swap
    // ---------------------------------------------------------------------

    /**
     * @notice Swap `oldAmountIn` of the offer's old token for HANS at the fixed rate. The old
     *         tokens are retired in this contract forever. The payout is priced on what
     *         actually arrived.
     */
    function swap(uint256 offerId, uint256 oldAmountIn) external nonReentrant returns (uint256 hansOut) {
        Offer storage o = _offer(offerId);
        if (oldAmountIn == 0) revert ZeroAmount();
        if (o.finalized || block.timestamp >= o.endTime) revert OfferClosed();
        if (msg.sender == treasury()) revert TreasuryCannotSwap();

        uint256 total = o.hansTotal;
        uint256 expected = o.oldExpected;
        // Fail fast on the requested amount (no partial fills). Checking the bound first means the
        // quote below can never overflow.
        if (oldAmountIn > _largestAcceptedInput(o.hansRemaining, total, expected)) revert ExceedsRemaining();
        if (Math.mulDiv(oldAmountIn, total, expected) == 0) revert AmountTooSmall();

        // Balance-delta intake: pay only for what actually arrived.
        IERC20 old = IERC20(o.oldToken);
        uint256 balanceBefore = old.balanceOf(address(this));
        old.safeTransferFrom(msg.sender, address(this), oldAmountIn);
        uint256 balanceAfter = old.balanceOf(address(this));
        if (balanceAfter <= balanceBefore) revert NothingReceived();
        uint256 received = balanceAfter - balanceBefore;
        if (received > oldAmountIn) revert ReceivedMoreThanSent();

        // received <= oldAmountIn and the payout is monotonic in the input, so hansOut fits in
        // what remains (checked above for oldAmountIn).
        hansOut = Math.mulDiv(received, total, expected);
        if (hansOut == 0) revert AmountTooSmall();

        o.hansRemaining -= hansOut;
        o.retired += received;
        emit Swapped(offerId, msg.sender, received, hansOut);

        hans.safeTransfer(msg.sender, hansOut);
    }

    // ---------------------------------------------------------------------
    // Finalization (permissionless)
    // ---------------------------------------------------------------------

    /**
     * @notice Close an expired offer. Leftover HANS goes to the `staking` target (the
     *         LeftoverStream) through notifyDistribution. Callable by anyone at or after
     *         `endTime`, exactly once. Finalize promptly: before the Thursday 00:00 UTC boundary
     *         after `endTime` (script/PlanOffer.s.sol, DEPLOYMENT.md).
     */
    function finalizeOffer(uint256 offerId) external nonReentrant {
        Offer storage o = _offer(offerId);
        if (o.finalized) revert AlreadyFinalized();
        if (block.timestamp < o.endTime) revert OfferStillOpen();

        o.finalized = true;
        uint256 leftover = o.hansRemaining;
        o.hansRemaining = 0;

        emit OfferFinalized(offerId, leftover);

        if (leftover > 0) {
            hans.forceApprove(address(staking), leftover);
            staking.notifyDistribution(leftover);
        }
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    function offerCount() external view returns (uint256) {
        return _offers.length;
    }

    function getOffer(uint256 offerId) external view returns (Offer memory) {
        return _offer(offerId);
    }

    function _offer(uint256 offerId) private view returns (Offer storage) {
        if (offerId >= _offers.length) revert UnknownOffer();
        return _offers[offerId];
    }
}
