// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC1155Receiver} from "@openzeppelin/contracts/token/ERC1155/IERC1155Receiver.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IHANSBallotMarket, MARKET_ACTION_LIST, MARKET_ACTION_SELL} from "./interfaces/IHANSBallotMarket.sol";
import {IHANSVoting} from "./interfaces/IHANSVoting.sol";
import {IHANSTreasurySource} from "./interfaces/IHANSStakingV3.sol";

/**
 * @title HANSBallotMarket ("Buy votes / Sell votes"): the two-sided ballot market of the HANS
 *        governance pilot
 * @notice Normative specification: docs/GOVERNANCE_V3_DESIGN.md §20 ("the spec"; § numbers below).
 *         The external interface, with the full rule summary, is IHANSBallotMarket.
 *
 *         Ballots: HANSVoting (mechanism after MarketDAO, github.com/evronm/marketDAO @ 0a7b7ce,
 *         MIT). The market is HANS's own design; no MarketDAO code is used, and no audit of
 *         MarketDAO covers this contract.
 *
 *         HOW IT WORKS
 *           - Asks escrow ballots. A seller lists with ONE transfer and no approval:
 *             voting.safeTransferFrom(seller, market, id, amount, listData(price)); the receiver
 *             hook records the ask. A bid escrows HANS: postBid pulls ceil(amount * price / 1e18).
 *           - Takers name the offers (the site picks the best; nothing is sorted on-chain):
 *             "buy now" is buyAsks (the buyer pays each seller directly, then receives every ballot
 *             in one transfer); "sell now" is a transfer with sellData (the hook forwards the
 *             ballots to each bidder and pays the seller from the bids' escrow). Every chosen fill
 *             happens in full or the whole call reverts (Q53); maxCost / minProceeds bound totals.
 *           - An order trades only in its proposal's voting week (t / EPOCH == B), stored at
 *             posting. After the close nothing trades: an unsold ask's ballots stay frozen here as
 *             the record (voting freezes them), and a bid's HANS goes back to its maker by its
 *             own `cancel` (any time) or by the permissionless `refundExpired` (the keeper).
 *           - Rounding protects makers: an ask fill costs the ceiling, a bid fill pays the floor, a
 *             bid escrows the ceiling, and a bid's residual returns to its maker (§20.5).
 *
 *         NO PRIVILEGES: no owner, setter, fee, pause, upgrade, sweep, delegatecall, selfdestruct,
 *         receive, fallback or payable function. The live Treasury (hans.treasury()) can never bid
 *         or buy, and a bid whose maker is the live Treasury cannot be filled. The market never
 *         votes, never asks for an approval, never calls staking and never calls an address a
 *         caller supplies (M10).
 */
contract HANSBallotMarket is IHANSBallotMarket, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    // ---------------------------------------------------------------------
    // Constants and immutables (§20.2)
    // ---------------------------------------------------------------------

    /// @inheritdoc IHANSBallotMarket
    uint256 public constant MAX_ORDERS_PER_CALL = 50;
    /// @inheritdoc IHANSBallotMarket
    uint256 public constant PRICE_SCALE = 1e18;

    /// @inheritdoc IHANSBallotMarket
    IHANSVoting public immutable voting;
    /// @inheritdoc IHANSBallotMarket
    IERC20 public immutable hans;
    /// @inheritdoc IHANSBallotMarket
    uint256 public immutable EPOCH;

    // ---------------------------------------------------------------------
    // Storage (§20.3)
    // ---------------------------------------------------------------------

    /// @dev Internal layout; the external view is IHANSBallotMarket.Order. Amounts and prices are
    ///      below 2^128 (checked at posting, Q60), so every q * p < 2^256 and no fill can overflow.
    struct OrderData {
        address maker; // slot 0: the seller (ask) or the buyer (bid)
        uint32 proposalId; // slot 0: the ballot id
        uint32 epoch; // slot 0: B, the week the order was posted in (= the proposal's voting week)
        Side side; // slot 0
        CloseReason closed; // slot 0 (240 of 256 bits): None while open or expired
        uint128 remaining; // slot 1: ask: ballots escrowed here; bid: ballots still wanted
        uint128 price; // slot 1: HANS wei per 1e18 ballot units, 1 .. 2^128 - 1
        uint256 escrow; // slot 2: bid: HANS held for it; ask: 0 (never written)
    }

    /// @dev Order ids run 1 .. orderCount (0 = none), one id space for both sides (Q57).
    mapping(uint256 orderId => OrderData) private _orders;
    /// @inheritdoc IHANSBallotMarket
    uint256 public orderCount;
    /// @dev Append-only, in posting order (no per-maker lists, Q63).
    mapping(uint256 proposalId => uint256[]) private _askIds;
    mapping(uint256 proposalId => uint256[]) private _bidIds;

    // ---------------------------------------------------------------------
    // Constructor (§20.6.1)
    // ---------------------------------------------------------------------

    /// @param voting_ The HANSVoting whose ballots this market trades, for ever (Q64).
    constructor(IHANSVoting voting_) {
        if (address(voting_) == address(0)) revert ZeroAddress();
        // An address without voting's ABI reverts here, as intended.
        IERC20 token = voting_.hans();
        uint256 epochLength = voting_.EPOCH();
        if (address(token) == address(0)) revert ZeroAddress(); // defensive: staking's HANS
        hans = token;
        EPOCH = epochLength;
        voting = voting_;
    }

    // ---------------------------------------------------------------------
    // The receiver hook: "list" and "sell now" (§20.6.2, §20.6.5, §20.6.10)
    // ---------------------------------------------------------------------

    /// @inheritdoc IERC1155Receiver
    /// @dev Runs inside the holder's own voting.safeTransferFrom(holder, market, id, amount, data),
    ///      after OpenZeppelin has moved the ballots here and voting has checked the window and the
    ///      Treasury rule. Any revert here reverts the holder's transfer: the holder keeps the
    ///      ballots and nothing else moves.
    function onERC1155Received(address operator, address from, uint256 id, uint256 amount, bytes calldata data)
        external
        nonReentrant
        returns (bytes4)
    {
        // Only real ballots: a fake ERC-1155 could otherwise list ballots that do not exist.
        if (msg.sender != address(voting)) revert NotBallots(msg.sender);
        // The maker is always the account that sent its own ballots (Q58); also rejects a mint.
        if (operator != from) revert OperatorNotMaker(operator, from);
        // Defence in depth: voting calls the hook only during the window (Q67).
        if (voting.state(id) != IHANSVoting.ProposalState.Voting) revert NotTrading(id);
        // No data (a plain transfer) never lands here by mistake. A first word with dirty high
        // bits is rejected by the ABI decoder (empty revert: ERC1155InvalidReceiver(market)).
        if (data.length < 32) revert InvalidMarketData();
        uint8 action = abi.decode(data[0:32], (uint8));
        if (action == MARKET_ACTION_LIST) {
            _list(from, id, amount, data);
        } else if (action == MARKET_ACTION_SELL) {
            _sell(from, id, amount, data);
        } else {
            revert InvalidMarketData();
        }
        return IERC1155Receiver.onERC1155Received.selector;
    }

    /// @inheritdoc IERC1155Receiver
    /// @dev Batch transfers to the market never succeed (ARCHITECTURE §2.5).
    function onERC1155BatchReceived(address, address, uint256[] calldata, uint256[] calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert BatchNotAccepted();
    }

    /// @dev LIST: record an ask of `amount` ballots (already here) at `price`. Effects only.
    function _list(address from, uint256 id, uint256 amount, bytes calldata data) private {
        (, uint256 price) = abi.decode(data, (uint8, uint256));
        _checkOrderSize(amount, price);
        uint256 orderId = _record(Side.Ask, from, id, amount, price, 0);
        emit AskPosted(orderId, id, from, amount, price);
    }

    /// @dev SELL: the `amount` ballots just received fill the chosen bids of `id`; the hook then
    ///      forwards each bid's ballots to its maker (voting's transfers are unguarded by design,
    ///      Q35), pays the seller the floored proceeds and returns any completed bid's residual.
    function _sell(address from, uint256 id, uint256 amount, bytes calldata data) private {
        (, Fill[] memory fills, uint256 minProceeds) = abi.decode(data, (uint8, Fill[], uint256));
        (address[] memory makers, uint256[] memory residuals, uint256 proceeds) = _sellEffects(from, id, amount, fills);
        if (proceeds < minProceeds) revert MinProceedsNotMet(proceeds, minProceeds);

        // Interactions, after every effect. Each bidder's receiver hook runs here.
        for (uint256 i; i < makers.length; ++i) {
            _sendBallots(makers[i], id, fills[i].amount);
        }
        if (proceeds > 0) hans.safeTransfer(from, proceeds);
        for (uint256 i; i < makers.length; ++i) {
            if (residuals[i] > 0) hans.safeTransfer(makers[i], residuals[i]);
        }
    }

    /// @dev SELL's checks and effects (§20.6.5 steps 6-9): every chosen bid is filled in full or
    ///      nothing is (Q53), and the fills must account for every ballot received.
    function _sellEffects(address from, uint256 id, uint256 amount, Fill[] memory fills)
        private
        returns (address[] memory makers, uint256[] memory residuals, uint256 proceeds)
    {
        uint256 n = _checkCount(fills.length);
        address tr = _treasury(); // once: nothing in the check phase can rotate it
        makers = new address[](n);
        residuals = new uint256[](n);
        uint256 filled;
        for (uint256 i; i < n; ++i) {
            uint256 paid;
            (makers[i], paid, residuals[i]) = _fillBid(id, from, tr, fills, i);
            filled += fills[i].amount;
            proceeds += paid;
        }
        // Every ballot sent goes to a chosen bid: the market keeps none.
        if (filled != amount) revert FillTotalMismatch(filled, amount);
    }

    /// @dev One SELL fill (§20.6.5 step 8): its checks, then its effects. Returns the bid's maker,
    ///      the seller's floored proceeds, and the residual returned if the bid completes.
    function _fillBid(uint256 id, address seller, address tr, Fill[] memory fills, uint256 i)
        private
        returns (address maker, uint256 paid, uint256 residual)
    {
        Fill memory f = fills[i];
        OrderData storage o = _checkFill(Side.Bid, id, i, i == 0 ? 0 : fills[i - 1].orderId, f.orderId, f.amount);
        maker = o.maker;
        // A bidder that became the Treasury after posting can never be filled (Q59).
        if (maker == tr) revert TreasuryNotAllowed(maker);

        paid = Math.mulDiv(f.amount, o.price, PRICE_SCALE); // floor: favours the bidder
        uint256 left = o.remaining - f.amount;
        uint256 escrow = o.escrow - paid; // Lemma MB: never underflows
        o.remaining = uint128(left);
        if (left == 0) {
            // Completed: the rounding residual (at most one wei per fill, Lemma MR) goes back to
            // the bidder in this same call (Q54), so a closed bid always holds 0 (M3).
            residual = escrow;
            escrow = 0;
            o.closed = CloseReason.Filled;
        }
        o.escrow = escrow;
        emit BidFilled(f.orderId, id, seller, f.amount, paid, left);
        if (left == 0) emit BidClosed(f.orderId, id, maker, CloseReason.Filled, residual);
    }

    // ---------------------------------------------------------------------
    // Bids (§20.6.3)
    // ---------------------------------------------------------------------

    /// @inheritdoc IHANSBallotMarket
    function postBid(uint256 proposalId, uint256 amount, uint256 price)
        external
        nonReentrant
        returns (uint256 orderId)
    {
        uint256 escrow;
        (orderId, escrow) = _postBid(proposalId, amount, price);
        hans.safeTransferFrom(msg.sender, address(this), escrow);
    }

    /// @inheritdoc IHANSBallotMarket
    function postBidWithPermit(
        uint256 proposalId,
        uint256 amount,
        uint256 price,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external nonReentrant returns (uint256 orderId) {
        uint256 escrow;
        (orderId, escrow) = _postBid(proposalId, amount, price);
        _permit(escrow, deadline, v, r, s);
        hans.safeTransferFrom(msg.sender, address(this), escrow);
    }

    /// @dev Checks and effects of a bid; the caller pulls the escrow last.
    function _postBid(uint256 proposalId, uint256 amount, uint256 price)
        private
        returns (uint256 orderId, uint256 escrow)
    {
        if (msg.sender == _treasury()) revert TreasuryNotAllowed(msg.sender); // A3: can't bid
        _checkOrderSize(amount, price);
        // Only during the vote (Q56). An unknown id reverts inside voting (UnknownProposal).
        if (voting.state(proposalId) != IHANSVoting.ProposalState.Voting) revert NotTrading(proposalId);

        escrow = Math.mulDiv(amount, price, PRICE_SCALE, Math.Rounding.Ceil); // covers every fill (Lemma MB)
        orderId = _record(Side.Bid, msg.sender, proposalId, amount, price, escrow);
        emit BidPosted(orderId, proposalId, msg.sender, amount, price, escrow);
    }

    // ---------------------------------------------------------------------
    // "Buy now" (§20.6.4)
    // ---------------------------------------------------------------------

    /// @inheritdoc IHANSBallotMarket
    function buyAsks(uint256 proposalId, Fill[] calldata fills, uint256 maxCost)
        external
        nonReentrant
        returns (uint256 amount, uint256 cost)
    {
        address[] memory makers;
        uint256[] memory costs;
        (amount, cost, makers, costs) = _buyEffects(proposalId, fills, maxCost);
        _buyInteractions(proposalId, amount, makers, costs);
    }

    /// @inheritdoc IHANSBallotMarket
    function buyAsksWithPermit(
        uint256 proposalId,
        Fill[] calldata fills,
        uint256 maxCost,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external nonReentrant returns (uint256 amount, uint256 cost) {
        address[] memory makers;
        uint256[] memory costs;
        (amount, cost, makers, costs) = _buyEffects(proposalId, fills, maxCost);
        _permit(maxCost, deadline, v, r, s);
        _buyInteractions(proposalId, amount, makers, costs);
    }

    /// @dev Checks and effects of a buy: every chosen ask is filled in full or nothing is (Q53).
    function _buyEffects(uint256 proposalId, Fill[] calldata fills, uint256 maxCost)
        private
        returns (uint256 amount, uint256 cost, address[] memory makers, uint256[] memory costs)
    {
        if (msg.sender == _treasury()) revert TreasuryNotAllowed(msg.sender); // A3: can't buy
        uint256 n = _checkCount(fills.length);
        makers = new address[](n);
        costs = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            (makers[i], costs[i]) = _fillAsk(proposalId, fills, i);
            amount += fills[i].amount;
            cost += costs[i];
        }
        if (cost > maxCost) revert MaxCostExceeded(cost, maxCost);
    }

    /// @dev One ask fill (§20.6.4 step 3): its checks, then its effects. Returns the ask's maker
    ///      and the buyer's ceiled cost.
    function _fillAsk(uint256 proposalId, Fill[] calldata fills, uint256 i)
        private
        returns (address maker, uint256 paid)
    {
        Fill calldata f = fills[i];
        OrderData storage o =
            _checkFill(Side.Ask, proposalId, i, i == 0 ? 0 : fills[i - 1].orderId, f.orderId, f.amount);
        maker = o.maker;
        paid = Math.mulDiv(f.amount, o.price, PRICE_SCALE, Math.Rounding.Ceil); // ceil: favours the seller
        uint256 left = o.remaining - f.amount;
        o.remaining = uint128(left);
        if (left == 0) o.closed = CloseReason.Filled;
        emit AskFilled(f.orderId, proposalId, msg.sender, f.amount, paid, left);
        if (left == 0) emit AskClosed(f.orderId, proposalId, maker, CloseReason.Filled, 0);
    }

    /// @dev The buyer pays each seller directly (the market never holds a buyer's HANS), then
    ///      receives every ballot in one transfer, so its receiver hook runs once and last.
    function _buyInteractions(uint256 proposalId, uint256 amount, address[] memory makers, uint256[] memory costs)
        private
    {
        for (uint256 i; i < makers.length; ++i) {
            hans.safeTransferFrom(msg.sender, makers[i], costs[i]);
        }
        _sendBallots(msg.sender, proposalId, amount);
    }

    // ---------------------------------------------------------------------
    // Cancel and refunds (§20.6.6, §20.6.7)
    // ---------------------------------------------------------------------

    /// @inheritdoc IHANSBallotMarket
    function cancel(uint256 orderId) external nonReentrant returns (uint256 returned) {
        OrderData storage o = _order(orderId);
        address maker = o.maker;
        if (msg.sender != maker) revert NotMaker(orderId);
        uint256 proposalId = o.proposalId;

        if (o.side == Side.Ask) {
            // After the close an ask's ballots cannot move: the ask stays Expired, its ballots
            // frozen here as the record (Q55). The window comes before the open check.
            if (_week() != o.epoch) revert NotTrading(proposalId);
            if (o.closed != CloseReason.None) revert OrderNotOpen(orderId);
            returned = o.remaining;
            o.remaining = 0;
            o.closed = CloseReason.Cancelled;
            emit AskClosed(orderId, proposalId, maker, CloseReason.Cancelled, returned);
            // A maker that cannot receive ERC-1155, or is now the live Treasury, cannot cancel:
            // the transfer reverts and the ask stays buyable until the close (Q59, Q66).
            _sendBallots(maker, proposalId, returned);
        } else {
            // A bid's HANS "can always be reclaimed by its owner": any time, also after the close.
            if (o.closed != CloseReason.None) revert OrderNotOpen(orderId);
            returned = _closeBid(orderId, o, CloseReason.Cancelled);
        }
    }

    /// @inheritdoc IHANSBallotMarket
    /// @dev Idempotent for the keeper (Q62): closed bids are skipped, so a race with a maker's own
    ///      cancel never fails the batch. A live bid reverts: only its maker may close it then.
    ///      Each bid's effects precede its own transfer; HANS has no transfer hooks.
    function refundExpired(uint256[] calldata bidIds) external nonReentrant returns (uint256 refunded, uint256 total) {
        uint256 n = _checkCount(bidIds.length);
        uint256 c = _week();
        for (uint256 i; i < n; ++i) {
            uint256 id = bidIds[i];
            OrderData storage o = _order(id);
            if (o.side != Side.Bid) revert WrongSide(id);
            if (o.closed != CloseReason.None) continue;
            if (c == o.epoch) revert NotExpired(id);
            total += _closeBid(id, o, CloseReason.Refunded); // to the bid's maker, never the caller
            ++refunded;
        }
    }

    /// @dev Closes an open bid (cancel or refund): all its escrow goes back to its maker, the
    ///      residual included. Effects, then the one HANS transfer.
    function _closeBid(uint256 orderId, OrderData storage o, CloseReason reason) private returns (uint256 amount) {
        amount = o.escrow; // >= 1 for every open bid (M3)
        address maker = o.maker;
        o.escrow = 0;
        o.remaining = 0;
        o.closed = reason;
        emit BidClosed(orderId, o.proposalId, maker, reason, amount);
        hans.safeTransfer(maker, amount);
    }

    // ---------------------------------------------------------------------
    // ERC-165 (§20.6.8)
    // ---------------------------------------------------------------------

    /// @inheritdoc IERC165
    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IERC1155Receiver).interfaceId || interfaceId == type(IERC165).interfaceId;
    }

    // ---------------------------------------------------------------------
    // Views (§20.6.9)
    // ---------------------------------------------------------------------

    /// @inheritdoc IHANSBallotMarket
    function order(uint256 orderId) external view returns (Order memory) {
        return _toView(orderId, _order(orderId), _week());
    }

    /// @inheritdoc IHANSBallotMarket
    function askCountIn(uint256 proposalId) external view returns (uint256) {
        return _askIds[proposalId].length;
    }

    /// @inheritdoc IHANSBallotMarket
    function bidCountIn(uint256 proposalId) external view returns (uint256) {
        return _bidIds[proposalId].length;
    }

    /// @inheritdoc IHANSBallotMarket
    function ordersIn(uint256 proposalId, Side side, uint256 cursor, uint256 count)
        external
        view
        returns (Order[] memory page)
    {
        uint256[] storage ids = _idsOf(proposalId, side);
        uint256 end = _pageEnd(cursor, count, ids.length);
        uint256 c = _week();
        page = new Order[](end > cursor ? end - cursor : 0);
        for (uint256 i = cursor; i < end; ++i) {
            uint256 id = ids[i];
            page[i - cursor] = _toView(id, _orders[id], c);
        }
    }

    /// @inheritdoc IHANSBallotMarket
    function openAsks(uint256 proposalId, uint256 cursor, uint256 maxScan)
        external
        view
        returns (Order[] memory page, uint256 nextCursor)
    {
        return _openPage(_askIds[proposalId], cursor, maxScan);
    }

    /// @inheritdoc IHANSBallotMarket
    function openBids(uint256 proposalId, uint256 cursor, uint256 maxScan)
        external
        view
        returns (Order[] memory page, uint256 nextCursor)
    {
        return _openPage(_bidIds[proposalId], cursor, maxScan);
    }

    /// @inheritdoc IHANSBallotMarket
    function refundableBids(uint256 proposalId, uint256 cursor, uint256 maxScan)
        external
        view
        returns (uint256[] memory bidIds, uint256 nextCursor)
    {
        uint256[] storage ids = _bidIds[proposalId];
        nextCursor = _pageEnd(cursor, maxScan, ids.length);
        uint256 c = _week();
        bidIds = new uint256[](nextCursor > cursor ? nextCursor - cursor : 0);
        uint256 k;
        for (uint256 i = cursor; i < nextCursor; ++i) {
            uint256 id = ids[i];
            OrderData storage o = _orders[id];
            if (o.closed == CloseReason.None && c > o.epoch) bidIds[k++] = id;
        }
        assembly ("memory-safe") {
            mstore(bidIds, k) // shrink to the matches (only the length word changes)
        }
    }

    /// @inheritdoc IHANSBallotMarket
    function quoteBuyAsks(uint256 proposalId, Fill[] calldata fills)
        external
        view
        returns (uint256 amount, uint256 cost)
    {
        return _quote(Side.Ask, proposalId, fills);
    }

    /// @inheritdoc IHANSBallotMarket
    function quoteSellToBids(uint256 proposalId, Fill[] calldata fills)
        external
        view
        returns (uint256 amount, uint256 proceeds)
    {
        return _quote(Side.Bid, proposalId, fills);
    }

    /// @inheritdoc IHANSBallotMarket
    function costOf(uint256 amount, uint256 price) external pure returns (uint256) {
        return Math.mulDiv(amount, price, PRICE_SCALE, Math.Rounding.Ceil);
    }

    /// @inheritdoc IHANSBallotMarket
    function proceedsOf(uint256 amount, uint256 price) external pure returns (uint256) {
        return Math.mulDiv(amount, price, PRICE_SCALE);
    }

    /// @inheritdoc IHANSBallotMarket
    function listData(uint256 price) external pure returns (bytes memory) {
        return abi.encode(MARKET_ACTION_LIST, price);
    }

    /// @inheritdoc IHANSBallotMarket
    function sellData(Fill[] calldata fills, uint256 minProceeds) external pure returns (bytes memory) {
        return abi.encode(MARKET_ACTION_SELL, fills, minProceeds);
    }

    // ---------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------

    /// @dev The fill checks of §20.6.4 step 3 / §20.6.5 step 8, in their normative order, shared by
    ///      both taker routes and both quotes (so a quote equals the call it quotes).
    function _checkFill(Side side, uint256 proposalId, uint256 i, uint256 prevId, uint256 orderId, uint256 q)
        private
        view
        returns (OrderData storage o)
    {
        // Strictly ascending ids: no order named twice (Q57).
        if (i > 0 && orderId <= prevId) revert FillsNotAscending(i);
        o = _order(orderId);
        if (o.side != side) revert WrongSide(orderId);
        // One election per call (handover §11).
        if (o.proposalId != proposalId) revert ProposalMismatch(orderId, proposalId);
        // Exact without an external call: B and EPOCH are immutable, and a Voting proposal can
        // no longer be cancelled (Q67).
        if (_week() != o.epoch) revert NotTrading(proposalId);
        if (o.closed != CloseReason.None) revert OrderNotOpen(orderId);
        if (q == 0) revert ZeroAmount();
        uint256 remaining = o.remaining;
        if (q > remaining) revert InsufficientRemaining(orderId, remaining, q);
    }

    /// @dev Amount and price bounds of a new order (Q60): both in 1 .. 2^128 - 1, so every fill's
    ///      q * p fits in 256 bits.
    function _checkOrderSize(uint256 amount, uint256 price) private pure {
        if (amount == 0) revert ZeroAmount();
        if (amount > type(uint128).max) revert AmountTooLarge(amount);
        if (price == 0 || price > type(uint128).max) revert InvalidPrice(price);
    }

    /// @dev Stores a new open order of the current week (its proposal is Voting, so the week is
    ///      B) and appends it to its proposal's list. An ask's escrow slot is never written.
    function _record(Side side, address maker, uint256 proposalId, uint256 amount, uint256 price, uint256 escrow)
        private
        returns (uint256 orderId)
    {
        orderId = ++orderCount;
        OrderData storage o = _orders[orderId];
        (o.maker, o.proposalId, o.epoch, o.side) = (maker, proposalId.toUint32(), _week().toUint32(), side);
        (o.remaining, o.price) = (uint128(amount), uint128(price));
        if (side == Side.Bid) o.escrow = escrow;
        _idsOf(proposalId, side).push(orderId);
    }

    /// @dev The market's only ballot movement: out of its own balance, never from anyone else's
    ///      (M10). Voting checks the window and the Treasury rule; the receiver's hook runs here.
    function _sendBallots(address to, uint256 id, uint256 amount) private {
        voting.safeTransferFrom(address(this), to, id, amount, "");
    }

    /// @dev What a taker call would move now, with its fill checks and sums: asks cost the ceiling
    ///      (no buyer or maxCost check, §20.6.4 steps 2-3), bids pay the floor and refuse a
    ///      Treasury maker (no seller or minProceeds check, §20.6.5 steps 6-8).
    function _quote(Side side, uint256 proposalId, Fill[] calldata fills)
        private
        view
        returns (uint256 amount, uint256 total)
    {
        uint256 n = _checkCount(fills.length);
        address tr = side == Side.Bid ? _treasury() : address(0);
        Math.Rounding rounding = side == Side.Ask ? Math.Rounding.Ceil : Math.Rounding.Floor;
        for (uint256 i; i < n; ++i) {
            Fill calldata f = fills[i];
            OrderData storage o =
                _checkFill(side, proposalId, i, i == 0 ? 0 : fills[i - 1].orderId, f.orderId, f.amount);
            if (side == Side.Bid && o.maker == tr) revert TreasuryNotAllowed(o.maker);
            amount += f.amount;
            total += Math.mulDiv(f.amount, o.price, PRICE_SCALE, rounding);
        }
    }

    /// @dev The stored order; an id outside 1 .. orderCount reverts UnknownOrder.
    function _order(uint256 orderId) private view returns (OrderData storage) {
        if (orderId == 0 || orderId > orderCount) revert UnknownOrder(orderId);
        return _orders[orderId];
    }

    /// @dev 1 .. MAX_ORDERS_PER_CALL entries per fill or refund list (gas safety, Q61).
    function _checkCount(uint256 n) private pure returns (uint256) {
        if (n == 0 || n > MAX_ORDERS_PER_CALL) revert InvalidOrderCount(n);
        return n;
    }

    /// @dev The Open orders among list positions [cursor, end), with end = min(cursor + maxScan, len).
    function _openPage(uint256[] storage ids, uint256 cursor, uint256 maxScan)
        private
        view
        returns (Order[] memory page, uint256 nextCursor)
    {
        nextCursor = _pageEnd(cursor, maxScan, ids.length);
        uint256 c = _week();
        page = new Order[](nextCursor > cursor ? nextCursor - cursor : 0);
        uint256 k;
        for (uint256 i = cursor; i < nextCursor; ++i) {
            uint256 id = ids[i];
            OrderData storage o = _orders[id];
            if (o.closed == CloseReason.None && c == o.epoch) page[k++] = _toView(id, o, c);
        }
        assembly ("memory-safe") {
            mstore(page, k) // shrink to the matches (only the length word changes)
        }
    }

    /// @dev min(cursor + count, len) with a saturating sum; a cursor at or past the end gives len.
    function _pageEnd(uint256 cursor, uint256 count, uint256 len) private pure returns (uint256) {
        if (cursor >= len) return len;
        return count >= len - cursor ? len : cursor + count;
    }

    function _idsOf(uint256 proposalId, Side side) private view returns (uint256[] storage) {
        return side == Side.Ask ? _askIds[proposalId] : _bidIds[proposalId];
    }

    /// @dev The external view of an order (§20.4's derived status, at week `c`).
    function _toView(uint256 orderId, OrderData storage o, uint256 c) private view returns (Order memory out) {
        uint256 epoch = o.epoch;
        CloseReason closed = o.closed;
        out.orderId = orderId;
        out.side = o.side;
        if (closed == CloseReason.None) {
            out.status = c == epoch ? OrderStatus.Open : OrderStatus.Expired;
        } else {
            // CloseReason Filled / Cancelled / Refunded (1, 2, 3) are OrderStatus 2, 3, 4.
            out.status = OrderStatus(uint8(closed) + 1);
        }
        out.maker = o.maker;
        out.proposalId = o.proposalId;
        out.epoch = epoch;
        out.closeTime = (epoch + 1) * EPOCH;
        out.remaining = o.remaining;
        out.price = o.price;
        out.escrow = o.escrow;
    }

    /// @dev Fail-open EIP-2612 permit (the lockWithPermit pattern, Q68): a front-run, missing or
    ///      invalid permit falls back to an existing allowance, checked by the pull that follows.
    function _permit(uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s) private {
        try IERC20Permit(address(hans)).permit(msg.sender, address(this), value, deadline, v, r, s) {} catch {}
    }

    /// @dev The current week, t / EPOCH (voting's and staking's week, G6).
    function _week() private view returns (uint256) {
        return block.timestamp / EPOCH;
    }

    /// @dev The live Treasury, read at the moment of each check (A3).
    function _treasury() private view returns (address) {
        return IHANSTreasurySource(address(hans)).treasury();
    }
}
