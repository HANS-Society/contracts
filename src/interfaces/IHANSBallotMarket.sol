// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC1155Receiver} from "@openzeppelin/contracts/token/ERC1155/IERC1155Receiver.sol";
import {IHANSVoting} from "./IHANSVoting.sol";

/// @dev The first ABI word of the `data` a holder passes to `HANSVoting.safeTransferFrom(holder,
///      market, id, amount, data)` names what the market does with the ballots it receives
///      (docs/GOVERNANCE_V3_DESIGN.md §20.6.10). Build `data` with `listData` / `sellData`.
uint8 constant MARKET_ACTION_LIST = 1; // abi.encode(MARKET_ACTION_LIST, uint256 price): post an ask
uint8 constant MARKET_ACTION_SELL = 2; // abi.encode(MARKET_ACTION_SELL, Fill[] fills, uint256 minProceeds)

/**
 * @title IHANSBallotMarket
 * @notice Full external interface of HANSBallotMarket, the two-sided ballot market of the HANS
 *         governance pilot ("Buy votes / Sell votes", FINAL-PLAN "Market", decision B9).
 *         Normative specification: docs/GOVERNANCE_V3_DESIGN.md §20.
 *
 *         Ballots are HANSVoting's ERC-1155 tokens (ballot id == proposal id; mechanism after
 *         MarketDAO, github.com/evronm/marketDAO @ 0a7b7ce, MIT). The market itself is HANS's own
 *         design; no MarketDAO code is used, and no audit covers this contract.
 *
 *         Summary:
 *           - Asks escrow ballots. A seller lists with one call and no approval:
 *             voting.safeTransferFrom(seller, market, id, amount, listData(price)). The market's
 *             receiver hook records the ask (maker = the seller; a third-party operator is refused).
 *           - Bids escrow HANS. A buyer posts `postBid(id, amount, price)` (or the permit variant);
 *             the market pulls escrow = ceil(amount * price / 1e18) from the buyer.
 *           - Takers choose the offers (the site picks the best; nothing is sorted on-chain):
 *               "buy now":  buyAsks(id, fills, maxCost) fills the chosen asks atomically; the buyer
 *                           pays each seller ceil(amount * price / 1e18) directly, then receives
 *                           the ballots in one transfer; the total may not exceed maxCost.
 *               "sell now": voting.safeTransferFrom(seller, market, id, amount, sellData(fills,
 *                           minProceeds)) fills the chosen bids atomically inside the hook; each
 *                           bidder receives its ballots, the seller receives
 *                           sum(floor(amount * price / 1e18)), never less than minProceeds.
 *                           Each bidder's receiver hook runs inside the seller's transfer and
 *                           chooses its revert data: a site never infers from it which offer
 *                           failed (spec §20.11, §20.12 "Sell votes" fill selection).
 *             Partial fills are allowed; every chosen fill happens in full or the call reverts.
 *           - Makers cancel: an ask while its vote is open (the ballots come back), a bid at any
 *             time (all its HANS comes back).
 *           - Everything stops at the proposal's close ((B + 1) * EPOCH, with B its voting week).
 *             After it, `refundExpired` (permissionless; the keeper calls it) returns each unfilled
 *             bid's HANS to its maker. Unsold ask ballots stay frozen here as the record.
 *           - The live Treasury (hans.treasury()) can never bid or buy. No fees, no admin, no
 *             owner, no pause, no upgrade, no sweep, nothing payable. The market never votes.
 *           - Rounding always protects makers: a buyer pays ceil, a seller hitting a bid receives
 *             floor, bid escrow is ceil, and a bid's rounding residual returns to its maker.
 */
interface IHANSBallotMarket is IERC1155Receiver {
    // ---------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------

    /// @notice Ask: ballots offered for HANS. Bid: HANS offered for ballots.
    enum Side {
        Ask,
        Bid
    }

    /// @notice How an order closed (stored). None: still open, or expired (frozen ask; bid not yet
    ///         refunded). Refunded: a bid returned by refundExpired after the close.
    enum CloseReason {
        None,
        Filled,
        Cancelled,
        Refunded
    }

    /// @notice Derived status (a function of the stored order and the time). Open: tradeable now.
    ///         Expired: its vote has closed with something left (an ask's ballots frozen here, a
    ///         bid's HANS awaiting refundExpired or the maker's cancel).
    enum OrderStatus {
        Open,
        Expired,
        Filled,
        Cancelled,
        Refunded
    }

    /// @notice One chosen offer in a taker call: fill `amount` ballot units of order `orderId`.
    ///         Lists must be strictly ascending by orderId (no order named twice).
    struct Fill {
        uint256 orderId;
        uint256 amount;
    }

    /// @notice One order's live state (returned by the views). `remaining` and `escrow` are live
    ///         values, 0 once the order closes; an order's original size, its fills and what came
    ///         back to its maker are only in the events (spec §20.3, §20.8, §20.12).
    struct Order {
        uint256 orderId;
        Side side;
        OrderStatus status;
        address maker;
        uint256 proposalId; // == the ballot id
        uint256 epoch; // B, the proposal's voting week: the order trades only while t / EPOCH == B
        uint256 closeTime; // (B + 1) * EPOCH
        uint256 remaining; // ask: ballots still escrowed here; bid: ballots still wanted
        uint256 price; // HANS wei per 1e18 ballot units (one whole ballot)
        uint256 escrow; // bid: HANS still held for it; ask: 0
    }

    // ---------------------------------------------------------------------
    // Events (ballot and HANS movements are also in TransferSingle / Transfer)
    // ---------------------------------------------------------------------

    /// @notice An ask was posted by a seller's transfer of `amount` ballots with listData(price).
    event AskPosted(
        uint256 indexed orderId, uint256 indexed proposalId, address indexed seller, uint256 amount, uint256 price
    );
    /// @notice A bid was posted; `escrow` = ceil(amount * price / 1e18) HANS was pulled from the buyer.
    event BidPosted(
        uint256 indexed orderId,
        uint256 indexed proposalId,
        address indexed buyer,
        uint256 amount,
        uint256 price,
        uint256 escrow
    );
    /// @notice `buyer` bought `amount` ballots of ask `orderId` for `cost` HANS (paid to the seller).
    event AskFilled(
        uint256 indexed orderId,
        uint256 indexed proposalId,
        address indexed buyer,
        uint256 amount,
        uint256 cost,
        uint256 remaining
    );
    /// @notice `seller` sold `amount` ballots into bid `orderId` (delivered to the bidder) for
    ///         `proceeds` HANS (paid from the bid's escrow).
    event BidFilled(
        uint256 indexed orderId,
        uint256 indexed proposalId,
        address indexed seller,
        uint256 amount,
        uint256 proceeds,
        uint256 remaining
    );
    /// @notice An ask closed: Filled (fully bought; 0 returned) or Cancelled (ballots returned).
    ///         Emitted exactly once per closed ask. An ask still holding ballots at its vote's
    ///         close never closes (its ballots stay frozen here).
    event AskClosed(
        uint256 indexed orderId,
        uint256 indexed proposalId,
        address indexed seller,
        CloseReason reason,
        uint256 ballotsReturned
    );
    /// @notice A bid closed: Filled (rounding residual returned), Cancelled (by its maker) or
    ///         Refunded (refundExpired). Emitted exactly once per closed bid; `hansReturned` went
    ///         to the bid's maker.
    event BidClosed(
        uint256 indexed orderId,
        uint256 indexed proposalId,
        address indexed buyer,
        CloseReason reason,
        uint256 hansReturned
    );

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    error ZeroAddress();
    error ZeroAmount();
    /// @notice An order amount above 2^128 - 1 ballot units.
    error AmountTooLarge(uint256 amount);
    /// @notice A price of 0 or above 2^128 - 1.
    error InvalidPrice(uint256 price);
    /// @notice A receiver hook called by any contract other than the bound HANSVoting.
    error NotBallots(address sender);
    /// @notice Ballots sent by an approved operator on someone else's behalf (operator != from).
    error OperatorNotMaker(address operator, address from);
    /// @notice Batch transfers to the market are never accepted.
    error BatchNotAccepted();
    /// @notice Transfer data that is not a known market action.
    error InvalidMarketData();
    /// @notice The proposal is not in its voting week now (Upcoming, closed or cancelled), or the
    ///         order's week is over.
    error NotTrading(uint256 proposalId);
    /// @notice The live Treasury may not bid or buy, and no ballot is ever delivered to it (A3).
    error TreasuryNotAllowed(address account);
    /// @notice An order list of 0 or more than MAX_ORDERS_PER_CALL entries.
    error InvalidOrderCount(uint256 count);
    /// @notice Fill lists must be strictly ascending by orderId; `index` breaks the order.
    error FillsNotAscending(uint256 index);
    error UnknownOrder(uint256 orderId);
    /// @notice An ask where a bid is required, or the reverse.
    error WrongSide(uint256 orderId);
    /// @notice The order belongs to another proposal than the one named.
    error ProposalMismatch(uint256 orderId, uint256 proposalId);
    /// @notice The order is closed (filled, cancelled or refunded).
    error OrderNotOpen(uint256 orderId);
    error InsufficientRemaining(uint256 orderId, uint256 remaining, uint256 amount);
    error MaxCostExceeded(uint256 cost, uint256 maxCost);
    error MinProceedsNotMet(uint256 proceeds, uint256 minProceeds);
    /// @notice "Sell now": the fills' amounts do not add up to the ballots transferred.
    error FillTotalMismatch(uint256 fillTotal, uint256 received);
    error NotMaker(uint256 orderId);
    /// @notice refundExpired on a bid whose vote has not closed.
    error NotExpired(uint256 orderId);

    // ---------------------------------------------------------------------
    // Constants and immutables
    // ---------------------------------------------------------------------

    /// @notice 50: the most orders one call may fill or refund (gas safety, not a product rule).
    function MAX_ORDERS_PER_CALL() external view returns (uint256);
    /// @notice 1e18: prices are HANS wei per 1e18 ballot units (one whole ballot).
    function PRICE_SCALE() external view returns (uint256);
    /// @notice The HANSVoting whose ballots this market trades (immutable).
    function voting() external view returns (IHANSVoting);
    /// @notice The HANS token (voting.hans(), read at construction); its live treasury() is excluded.
    function hans() external view returns (IERC20);
    /// @notice Week length (voting.EPOCH(), read at construction; 604,800 s on production chains).
    function EPOCH() external view returns (uint256);

    // ---------------------------------------------------------------------
    // Makers (asks are posted through the receiver hook: see MARKET_ACTION_LIST)
    // ---------------------------------------------------------------------

    /// @notice Offer to buy `amount` ballot units of `proposalId` at `price` HANS wei per 1e18
    ///         units. Pulls escrow = ceil(amount * price / 1e18) HANS (needs that allowance).
    function postBid(uint256 proposalId, uint256 amount, uint256 price) external returns (uint256 orderId);

    /// @notice postBid with an EIP-2612 permit for exactly the escrow, tried fail-open
    ///         (like HANSStakingV3.lockWithPermit): an existing allowance still works.
    function postBidWithPermit(
        uint256 proposalId,
        uint256 amount,
        uint256 price,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external returns (uint256 orderId);

    /// @notice Close your own open order. Ask: only while its vote is open; its ballots come back.
    ///         Bid: any time; all its remaining HANS comes back. Returns the amount returned.
    function cancel(uint256 orderId) external returns (uint256 returned);

    // ---------------------------------------------------------------------
    // Takers ("sell now" is a transfer with MARKET_ACTION_SELL data through the receiver hook)
    // ---------------------------------------------------------------------

    /// @notice "Buy now": fill the chosen asks of `proposalId` atomically. Pays each seller
    ///         ceil(amount * price / 1e18) HANS directly, then receives all the ballots in one
    ///         transfer. Reverts if the total exceeds maxCost.
    function buyAsks(uint256 proposalId, Fill[] calldata fills, uint256 maxCost)
        external
        returns (uint256 amount, uint256 cost);

    /// @notice buyAsks with an EIP-2612 permit for `maxCost`, tried fail-open.
    function buyAsksWithPermit(
        uint256 proposalId,
        Fill[] calldata fills,
        uint256 maxCost,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external returns (uint256 amount, uint256 cost);

    // ---------------------------------------------------------------------
    // Keeper (permissionless)
    // ---------------------------------------------------------------------

    /// @notice After their vote's close, return the HANS of the given bids to their makers.
    ///         Already-closed bids are skipped; a bid whose vote is still open reverts NotExpired.
    function refundExpired(uint256[] calldata bidIds) external returns (uint256 refunded, uint256 total);

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @notice Number of orders ever posted (ids are 1 .. orderCount, asks and bids together).
    function orderCount() external view returns (uint256);
    function order(uint256 orderId) external view returns (Order memory);
    /// @notice Number of asks / bids ever posted for `proposalId` (any status).
    function askCountIn(uint256 proposalId) external view returns (uint256);
    function bidCountIn(uint256 proposalId) external view returns (uint256);
    /// @notice Orders of one side of `proposalId`, any status, positions [cursor, cursor + count)
    ///         of its append-only list (clipped to the list), with their live fields (see Order).
    function ordersIn(uint256 proposalId, Side side, uint256 cursor, uint256 count)
        external
        view
        returns (Order[] memory page);
    /// @notice The open asks / bids among list positions [cursor, cursor + maxScan) of
    ///         `proposalId`. Continue from `nextCursor` until it equals askCountIn / bidCountIn.
    function openAsks(uint256 proposalId, uint256 cursor, uint256 maxScan)
        external
        view
        returns (Order[] memory page, uint256 nextCursor);
    function openBids(uint256 proposalId, uint256 cursor, uint256 maxScan)
        external
        view
        returns (Order[] memory page, uint256 nextCursor);
    /// @notice The bids refundExpired would refund now, among positions [cursor, cursor + maxScan).
    function refundableBids(uint256 proposalId, uint256 cursor, uint256 maxScan)
        external
        view
        returns (uint256[] memory bidIds, uint256 nextCursor);
    /// @notice What buyAsks(proposalId, fills, ...) would move now: the ballots and the HANS cost
    ///         (same fill checks; no caller or maxCost check).
    function quoteBuyAsks(uint256 proposalId, Fill[] calldata fills)
        external
        view
        returns (uint256 amount, uint256 cost);
    /// @notice What a "sell now" of these fills would move now: the ballots and the HANS proceeds
    ///         (same fill checks; no seller or minProceeds check).
    function quoteSellToBids(uint256 proposalId, Fill[] calldata fills)
        external
        view
        returns (uint256 amount, uint256 proceeds);

    /// @notice ceil(amount * price / 1e18): what a buyer pays for an ask fill, and a bid's escrow.
    function costOf(uint256 amount, uint256 price) external pure returns (uint256);
    /// @notice floor(amount * price / 1e18): what a seller receives for a bid fill.
    function proceedsOf(uint256 amount, uint256 price) external pure returns (uint256);
    /// @notice abi.encode(MARKET_ACTION_LIST, price): the transfer data that posts an ask.
    function listData(uint256 price) external pure returns (bytes memory);
    /// @notice abi.encode(MARKET_ACTION_SELL, fills, minProceeds): the transfer data that sells
    ///         into the chosen bids.
    function sellData(Fill[] calldata fills, uint256 minProceeds) external pure returns (bytes memory);
}
