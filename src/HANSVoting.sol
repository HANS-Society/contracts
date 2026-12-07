// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC1155} from "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IHANSVoting} from "./interfaces/IHANSVoting.sol";
import {
    IHANSVotingIssuer,
    BALLOT_CHOICE_KEEP,
    BALLOT_CHOICE_YES,
    BALLOT_CHOICE_NO
} from "./interfaces/IHANSVotingIssuer.sol";
import {IHANSStakingV3Eligibility, IHANSTreasurySource} from "./interfaces/IHANSStakingV3.sol";

/**
 * @title HANSVoting ("HANS Ballots"): the merger-voting contract of the HANS governance pilot
 * @notice Normative specification: docs/GOVERNANCE_V3_DESIGN.md §19 ("the spec"; § numbers below).
 *         The external interface, with the full rule summary, is IHANSVoting.
 *
 *         Voting mechanism after MarketDAO (github.com/evronm/marketDAO @ 0a7b7ce, MIT): one
 *         ERC-1155 ballot id per proposal, ballots claimed on demand, tradeable during a fixed
 *         election, YES/NO tally. No MarketDAO code is used, and no audit of MarketDAO covers
 *         this contract.
 *
 *         HOW IT FITS TOGETHER
 *           - A proposal names a voting week B. It opens at B * EPOCH (staking's snapshot boundary
 *             for that week) and closes at (B + 1) * EPOCH. Its denominator is staking's recorded
 *             eligible total E(B), copied in by `open` or by the week's first claim.
 *           - Ballots come only from staking: `HANSStakingV3.claimBallots` verifies the claimer's
 *             positions, sets their voting holds, then calls `issue` here as its last step. Every
 *             live proposal of the week gets the same `amount`: KEEP mints that many ballots,
 *             YES / NO tally them directly ("Claim & vote", no ballot minted).
 *           - `vote` burns the caller's own ballots into the tally. Ballots (any route: mint,
 *             transfer, burn) move only while their proposal is Voting, and never to the live
 *             Treasury. After the close they stay frozen in place as the record.
 *           - The outcome is a pure view of the stored tallies and the time (§19.5). There is no
 *             finalize transaction and no early decision.
 *
 *         PRIVILEGES (and nothing else): `issue` (staking only); `setProposer` and `setPolicy`
 *         (governance = the HANS timelock, delayed and vetoable); `createProposal` and
 *         `cancelProposal` (proposers). No owner, pause, upgrade, URI setter, proposal edit,
 *         sweep or payable function. The contract holds no HANS or ETH, and it does not implement
 *         IERC1155Receiver, so ballots can never be sent to it.
 */
contract HANSVoting is ERC1155, ReentrancyGuardTransient, IHANSVoting {
    using SafeCast for uint256;

    // ---------------------------------------------------------------------
    // Constants and immutables (§19.2)
    // ---------------------------------------------------------------------

    /// @inheritdoc IHANSVoting
    bytes32 public constant MERGER_MINT = keccak256("HANS.MERGER_MINT.v1");
    /// @inheritdoc IHANSVoting
    uint256 public constant MAX_PROPOSALS_PER_EPOCH = 8;
    /// @inheritdoc IHANSVoting
    uint256 public constant MIN_OFFER_DURATION = 1 days;
    /// @inheritdoc IHANSVoting
    uint256 public constant MAX_OFFER_DURATION = 365 days;
    uint256 private constant BPS = 10_000;

    /// @inheritdoc IHANSVoting
    IHANSStakingV3Eligibility public immutable staking;
    /// @inheritdoc IHANSVoting
    IERC20 public immutable hans;
    /// @inheritdoc IHANSVoting
    address public immutable governance;
    /// @inheritdoc IHANSVoting
    uint256 public immutable EPOCH;
    /// @inheritdoc IHANSVoting
    uint256 public immutable minNotice;
    /// @inheritdoc IHANSVoting
    uint256 public immutable maxLeadEpochs;

    // ---------------------------------------------------------------------
    // Storage (§19.3)
    // ---------------------------------------------------------------------

    /// @dev Internal layout; the external views are IHANSVoting.Proposal / Tally / MintRequest.
    ///      Counts are full uint256 (Q23): E can pass 2^128 once the uncapped supply does.
    struct ProposalData {
        bytes32 category; // slot 0
        uint32 epoch; // slot 1: B (>= 1 for every real proposal; 0 = no such proposal)
        uint16 quorumBps; // slot 1: copied from policyOf[category] at creation
        uint16 approvalBps; // slot 1: copied at creation
        bool cancelled; // slot 1
        bool opened; // slot 1: eligibleTotal recorded
        address proposer; // slot 1 (240 of 256 bits)
        uint256 eligibleTotal; // slot 2: E
        uint256 issued; // slot 3: I
        uint256 yes; // slot 4: Y
        uint256 no; // slot 5: N
        MergerPackage pkg; // slots 6-13 (+ string data), written once at creation
    }

    /// @dev Proposal ids run 1 .. proposalCount; the ballot id IS the proposal id.
    mapping(uint256 proposalId => ProposalData) private _proposals;
    /// @inheritdoc IHANSVoting
    uint256 public proposalCount;
    /// @notice Append-only list of every proposal of a voting week, cancelled ones included, so
    ///         the positional `choices` of a claim never shift (Q27). Getter: proposalsIn(epoch, i).
    mapping(uint256 epoch => uint256[]) public proposalsIn;
    /// @inheritdoc IHANSVoting
    mapping(address account => bool) public isProposer;
    /// @inheritdoc IHANSVoting
    mapping(bytes32 category => Policy) public policyOf;

    // ---------------------------------------------------------------------
    // Constructor (§19.6.1)
    // ---------------------------------------------------------------------

    /// @param staking_ The HANSStakingV3 whose `initialVoting` is this contract's address.
    /// @param governance_ The HANS timelock: the only caller of setProposer and setPolicy.
    /// @param proposers_ The initial proposers (the Gov Safe at launch, A5).
    /// @param minNotice_ Least seconds between creation and opening (86,400 in production).
    /// @param maxLeadEpochs_ Most weeks ahead a proposal may be scheduled (4 in production).
    /// @param uri_ ERC-1155 metadata URI for every ballot id (no setter, Q33).
    constructor(
        IHANSStakingV3Eligibility staking_,
        address governance_,
        address[] memory proposers_,
        uint256 minNotice_,
        uint256 maxLeadEpochs_,
        string memory uri_
    ) ERC1155(uri_) {
        if (address(staking_) == address(0) || governance_ == address(0)) {
            revert ZeroAddress();
        }
        // G6: the week is staking's. An address without staking's ABI reverts here, as intended.
        uint256 epochLength = staking_.EPOCH();
        IERC20 token = staking_.hans();
        // Satisfiability (§19.4): earliest <= latest at every time iff
        // 1 <= minNotice <= (maxLeadEpochs - 1) * EPOCH + 1. Checked arithmetic: an absurd
        // maxLeadEpochs_ panics instead.
        if (minNotice_ == 0 || maxLeadEpochs_ == 0 || minNotice_ > (maxLeadEpochs_ - 1) * epochLength + 1) {
            revert InvalidCalendar(minNotice_, maxLeadEpochs_);
        }
        EPOCH = epochLength;
        hans = token;
        staking = staking_;
        governance = governance_;
        minNotice = minNotice_;
        maxLeadEpochs = maxLeadEpochs_;

        // B8 seed: 30% quorum of E, 51% YES of cast, LOCKED product rules (handover §2).
        policyOf[MERGER_MINT] = Policy(3000, 5100, true);
        emit PolicySet(MERGER_MINT, 3000, 5100, true);

        for (uint256 i; i < proposers_.length; ++i) {
            address p = proposers_[i];
            if (p == address(0)) revert ZeroAddress();
            isProposer[p] = true;
            emit ProposerSet(p, true);
        }
    }

    // ---------------------------------------------------------------------
    // Proposals (§19.6.2, §19.6.3)
    // ---------------------------------------------------------------------

    /// @inheritdoc IHANSVoting
    function createProposal(bytes32 category, uint256 epoch, MergerPackage calldata pkg)
        external
        returns (uint256 proposalId)
    {
        if (!isProposer[msg.sender]) revert NotProposer(msg.sender);
        Policy memory pol = policyOf[category];
        if (!pol.enabled) revert CategoryDisabled(category); // a never-set category is disabled
        // A2 calendar: opens at least minNotice from now, at most maxLeadEpochs weeks ahead. The
        // bounds are computed from the clock, so a caller-supplied week is never multiplied.
        (uint256 earliest, uint256 latest) = _creatableEpochs();
        if (epoch < earliest) revert VotingWeekTooSoon(epoch, earliest);
        if (epoch > latest) revert VotingWeekTooFar(epoch, latest);
        uint256[] storage week = proposalsIn[epoch];
        if (week.length >= MAX_PROPOSALS_PER_EPOCH) revert WeekFull(epoch); // cancelled count (Q27)
        // The package (ARCHITECTURE §2.3's list exactly; the other fields are stored as given, Q28).
        if (pkg.mintAmount == 0) revert ZeroMintAmount();
        if (pkg.termsHash == bytes32(0)) revert ZeroTermsHash();
        if (pkg.oldToken == address(0)) revert ZeroOldToken();
        if (pkg.oldTokenTotal == 0) revert ZeroOldTokenTotal();
        if (pkg.offerDuration < MIN_OFFER_DURATION || pkg.offerDuration > MAX_OFFER_DURATION) {
            revert InvalidOfferDuration(pkg.offerDuration);
        }

        proposalId = ++proposalCount;
        ProposalData storage p = _proposals[proposalId];
        p.category = category;
        p.epoch = epoch.toUint32(); // <= c + maxLeadEpochs: below 2^32 until the year 490,000
        // B8: the policy is copied; nothing ever re-reads policyOf for an existing proposal.
        p.quorumBps = pol.quorumBps;
        p.approvalBps = pol.approvalBps;
        p.proposer = msg.sender;
        p.pkg = pkg; // fixed for ever: there is no edit function (handover §8.1)
        week.push(proposalId);
        emit ProposalCreated(
            proposalId, epoch, pkg.termsHash, category, msg.sender, pol.quorumBps, pol.approvalBps, pkg
        );
    }

    /// @inheritdoc IHANSVoting
    /// @dev Any proposer may cancel any Upcoming proposal (B7: "a proposer"). Nothing exists to
    ///      release: no ballot, tally, E or hold can exist before the proposal opens.
    function cancelProposal(uint256 proposalId) external {
        if (!isProposer[msg.sender]) revert NotProposer(msg.sender);
        ProposalData storage p = _proposal(proposalId);
        if (p.cancelled || _week() >= p.epoch) revert NotUpcoming(proposalId); // t >= start
        p.cancelled = true;
        emit ProposalCancelled(proposalId, msg.sender);
    }

    // ---------------------------------------------------------------------
    // Opening and issuance (§19.6.4, §19.6.5)
    // ---------------------------------------------------------------------

    /// @inheritdoc IHANSVoting
    /// @dev Current week only, so a week that is over can never be opened afterwards (Q34).
    ///      Idempotent for the keeper: 0 opened is not an error. The only external calls go to
    ///      staking (trusted, immutable), before this call's first write.
    function open(uint256 epoch) external nonReentrant returns (uint256 opened) {
        uint256 c = _week();
        if (epoch != c) revert NotCurrentWeek(epoch, c);
        uint256[] storage ids = proposalsIn[epoch];
        uint256 n = ids.length;
        uint256 eligible;
        for (uint256 i; i < n; ++i) {
            uint256 id = ids[i];
            ProposalData storage p = _proposals[id];
            if (p.cancelled || p.opened) continue;
            if (opened == 0) {
                // First proposal to open: make sure staking has recorded E(epoch), then read it.
                if (staking.eligibleAtPlusOne(epoch) == 0) staking.checkpoint(type(uint256).max);
                eligible = staking.eligibleAt(epoch);
            }
            _open(p, id, epoch, eligible);
            ++opened;
        }
    }

    /// @inheritdoc IHANSVotingIssuer
    /// @dev The §12.3 protocol. Staking calls this last in claimBallots, after verifying the
    ///      positions, setting their holds and recording their claim for the week, so any revert
    ///      here (a receiver rejecting the KEEP mint included) rolls the whole claim back.
    function issue(address owner, uint256 epoch, uint256 amount, uint8[] calldata choices) external nonReentrant {
        if (msg.sender != address(staking)) revert OnlyStaking(); // MarketDAO PoC8
        if (epoch != _week()) revert NotCurrentWeek(epoch, _week()); // tripwire: staking passes c (G1)
        // Once, before any choice (Q32): a claim by the live Treasury fails whatever its choices.
        if (owner == _treasury()) revert TreasuryNotAllowed(owner);
        uint256[] storage ids = proposalsIn[epoch];
        if (choices.length != ids.length) revert ChoicesLengthMismatch(choices.length, ids.length);

        uint256[] memory keepIds = new uint256[](choices.length); // the in-memory mint list (KEEP)
        uint256 keeps;
        uint256 live;
        // E(epoch) + 1 once read from staking (at most once per call), 0 before. Staking records
        // E + 1 itself (eligibleAtPlusOne), so E + 1 cannot overflow here.
        uint256 weekEPlusOne;
        for (uint256 i; i < choices.length; ++i) {
            uint8 ch = choices[i];
            if (ch > BALLOT_CHOICE_NO) revert InvalidChoice(i, ch); // every slot, cancelled included
            uint256 id = ids[i];
            ProposalData storage p = _proposals[id];
            // Q11: a cancelled proposal's choice is ignored. Cancellation ends before the week
            // starts and slots never shift, so this can never move a vote the signer did not sign.
            if (p.cancelled) continue;
            ++live;
            if (!p.opened) {
                // Lazy open (the keeper's open() has not run). A view only: never checkpoint from
                // inside issue (§8.8); the claim's own checkpoint recorded E(epoch) (G2).
                if (weekEPlusOne == 0) weekEPlusOne = staking.eligibleAt(epoch) + 1;
                _open(p, id, epoch, weekEPlusOne - 1);
            }
            _issueTo(owner, amount, ch, p, id); // owner first: keeps the stack within reach
            if (ch == BALLOT_CHOICE_KEEP) keepIds[keeps++] = id;
        }
        if (live == 0) revert NoLiveProposal(epoch); // nothing to vote on: the claim fails, no hold

        // Interaction, last. One id: _mint, so the receiver sees onERC1155Received like a plain
        // transfer (OZ 5.7.0's _mintBatch calls the batch hook even for one id, Q37).
        if (keeps == 1) {
            _mint(owner, keepIds[0], amount, "");
        } else if (keeps > 1) {
            uint256[] memory mintIds = new uint256[](keeps);
            uint256[] memory amounts = new uint256[](keeps);
            for (uint256 i; i < keeps; ++i) {
                mintIds[i] = keepIds[i];
                amounts[i] = amount;
            }
            _mintBatch(owner, mintIds, amounts, "");
        }
    }

    // ---------------------------------------------------------------------
    // Casting (§19.6.6)
    // ---------------------------------------------------------------------

    /// @inheritdoc IHANSVoting
    /// @dev Burns only the caller's own ballots, so an approved operator (a market) can never vote
    ///      for a holder, and the burn and the tally use the same id, so a ballot of election A
    ///      cannot vote in election B (MarketDAO PoC5). Votes are final (B6). Not nonReentrant
    ///      (Q35): receiver hooks (smart wallets, the market) may cast.
    function vote(uint256 proposalId, bool support, uint256 amount) external {
        ProposalData storage p = _proposal(proposalId);
        if (!_isVoting(p)) revert NotVoting(proposalId);
        if (amount == 0) revert ZeroAmount();
        if (msg.sender == _treasury()) revert TreasuryNotAllowed(msg.sender);
        _burn(msg.sender, proposalId, amount); // ERC1155InsufficientBalance if short
        if (support) {
            p.yes += amount;
        } else {
            p.no += amount;
        }
        emit VoteCast(proposalId, msg.sender, support, amount);
    }

    // ---------------------------------------------------------------------
    // Governance (§19.6.8, §19.6.9): the timelock only
    // ---------------------------------------------------------------------

    /// @inheritdoc IHANSVoting
    /// @dev Idempotent. A removed proposer's existing proposals are unaffected.
    function setProposer(address account, bool allowed) external {
        if (msg.sender != governance) revert OnlyGovernance();
        if (account == address(0)) revert ZeroAddress();
        isProposer[account] = allowed;
        emit ProposerSet(account, allowed);
    }

    /// @inheritdoc IHANSVoting
    /// @dev Affects only proposals created afterwards (B8). Voting sets no floors: the adapter
    ///      refuses MERGER_MINT results below 30% / 51% / 7 days (Q29). Disabling a category
    ///      stops new proposals only.
    function setPolicy(bytes32 category, Policy calldata policy) external {
        if (msg.sender != governance) revert OnlyGovernance();
        if (category == bytes32(0) || policy.quorumBps > BPS || policy.approvalBps > BPS) {
            revert InvalidPolicy(category);
        }
        policyOf[category] = policy;
        emit PolicySet(category, policy.quorumBps, policy.approvalBps, policy.enabled);
    }

    // ---------------------------------------------------------------------
    // Ballot rules on every route (§19.6.7, §19.7)
    // ---------------------------------------------------------------------

    /// @dev OpenZeppelin 5.x routes every mint, burn, single and batch transfer through _update.
    ///      Deliberately NOT checked: the operator (standard approvals work, so a market may move a
    ///      seller's ballots), `from == treasury()` (a Treasury that received ballots before a
    ///      rotation may give them away but never cast them, Q26), and any venue identity.
    function _update(address from, address to, uint256[] memory ids, uint256[] memory values) internal override {
        // 1. Route (tripwire): mints only from staking's call into issue, burns only of the
        //    caller's own ballots (vote). Public transfers can never mint or burn (OZ rejects a
        //    zero from / to there).
        if (from == address(0)) {
            if (msg.sender != address(staking)) revert BallotRouteNotAllowed();
        } else if (to == address(0)) {
            if (msg.sender != from) revert BallotRouteNotAllowed();
        }
        // 2. Treasury (A3): the live Treasury never receives a ballot, by mint or transfer.
        if (to != address(0) && to == _treasury()) revert TreasuryNotAllowed(to);
        // 3. Window: every id must be a known proposal that is Voting now (MarketDAO PoC6, P12).
        //    After the close, balances stay in place, readable and immovable.
        for (uint256 i; i < ids.length; ++i) {
            uint256 id = ids[i];
            if (!_isVoting(_proposals[id])) revert BallotsFrozen(id);
        }
        super._update(from, to, ids, values);
    }

    // ---------------------------------------------------------------------
    // Views (§19.6.10)
    // ---------------------------------------------------------------------

    /// @inheritdoc IHANSVoting
    function currentEpoch() external view returns (uint256) {
        return _week();
    }

    /// @inheritdoc IHANSVoting
    function creatableEpochs() external view returns (uint256 earliestEpoch, uint256 latestEpoch) {
        return _creatableEpochs();
    }

    /// @inheritdoc IHANSVotingIssuer
    function proposalCountIn(uint256 epoch) external view returns (uint256) {
        return proposalsIn[epoch].length;
    }

    /// @inheritdoc IHANSVoting
    function proposalIdsIn(uint256 epoch) external view returns (uint256[] memory) {
        return proposalsIn[epoch];
    }

    /// @inheritdoc IHANSVoting
    function proposal(uint256 proposalId) external view returns (Proposal memory out) {
        ProposalData storage p = _proposal(proposalId);
        out.category = p.category;
        out.epoch = p.epoch;
        out.startTime = uint256(p.epoch) * EPOCH;
        out.endTime = out.startTime + EPOCH;
        out.quorumBps = p.quorumBps;
        out.approvalBps = p.approvalBps;
        out.proposer = p.proposer;
        out.cancelled = p.cancelled;
        out.opened = p.opened;
        out.eligibleTotal = p.eligibleTotal;
        out.issued = p.issued;
        out.yes = p.yes;
        out.no = p.no;
        out.state = _state(p);
        out.pkg = p.pkg;
    }

    /// @inheritdoc IHANSVoting
    function state(uint256 proposalId) external view returns (ProposalState) {
        return _state(_proposal(proposalId));
    }

    /// @inheritdoc IHANSVoting
    /// @dev quorumMet && approvalMet is "passing if it closed now"; the final word is `state`.
    function tally(uint256 proposalId) external view returns (Tally memory out) {
        ProposalData storage p = _proposal(proposalId);
        out.eligibleTotal = p.eligibleTotal;
        out.issued = p.issued;
        out.yes = p.yes;
        out.no = p.no;
        out.cast = out.yes + out.no;
        out.uncast = out.issued - out.cast; // V2: the ballots in circulation
        (out.quorumVotes, out.quorumMet, out.approvalMet) =
            _thresholds(out.eligibleTotal, out.yes, out.no, p.quorumBps, p.approvalBps);
    }

    /// @inheritdoc IHANSVoting
    /// @dev No strings, so an on-chain read (the Stage 4 adapter) costs bounded gas.
    function mintRequest(uint256 proposalId) external view returns (MintRequest memory out) {
        ProposalData storage p = _proposal(proposalId);
        out.category = p.category;
        out.epoch = p.epoch;
        out.startTime = uint256(p.epoch) * EPOCH;
        out.endTime = out.startTime + EPOCH;
        out.quorumBps = p.quorumBps;
        out.approvalBps = p.approvalBps;
        out.cancelled = p.cancelled;
        out.opened = p.opened;
        out.eligibleTotal = p.eligibleTotal;
        out.issued = p.issued;
        out.yes = p.yes;
        out.no = p.no;
        out.mintAmount = p.pkg.mintAmount;
        out.termsHash = p.pkg.termsHash;
        out.state = _state(p);
    }

    // ---------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------

    /// @dev Records the denominator E of a live proposal of the current week (open or issue).
    function _open(ProposalData storage p, uint256 id, uint256 epoch, uint256 eligible) private {
        p.opened = true;
        p.eligibleTotal = eligible;
        emit ProposalOpened(id, epoch, eligible);
    }

    /// @dev One live proposal's share of a claim: I += amount (never above E), then the KEEP /
    ///      YES / NO effect. KEEP ballots are minted by the caller, last.
    function _issueTo(address owner, uint256 amount, uint8 ch, ProposalData storage p, uint256 id) private {
        uint256 issued = p.issued + amount;
        p.issued = issued;
        uint256 eligible = p.eligibleTotal;
        if (issued > eligible) revert IssuedExceedsEligible(id, issued, eligible); // tripwire (G3)
        emit BallotsIssued(id, owner, amount, ch);
        if (ch == BALLOT_CHOICE_YES) {
            p.yes += amount;
            emit VoteCast(id, owner, true, amount);
        } else if (ch == BALLOT_CHOICE_NO) {
            p.no += amount;
            emit VoteCast(id, owner, false, amount);
        }
    }

    /// @dev The current week, t / EPOCH. With B = a proposal's week: t < start <=> week < B, and
    ///      start <= t < end <=> week == B (floor division), so the window checks below compare
    ///      week numbers and never multiply.
    function _week() private view returns (uint256) {
        return block.timestamp / EPOCH;
    }

    /// @dev (earliest, latest) of §19.4: earliest = ceil((t + minNotice) / EPOCH), latest =
    ///      c + maxLeadEpochs. The constructor's satisfiability check makes earliest <= latest.
    function _creatableEpochs() private view returns (uint256 earliest, uint256 latest) {
        earliest = Math.ceilDiv(block.timestamp + minNotice, EPOCH);
        latest = _week() + maxLeadEpochs;
    }

    /// @dev The stored proposal; unknown ids (0 included) revert UnknownProposal, so every view
    ///      and the adapter fail closed.
    function _proposal(uint256 proposalId) private view returns (ProposalData storage p) {
        p = _proposals[proposalId];
        if (p.epoch == 0) revert UnknownProposal(proposalId); // every real proposal has B >= 1
    }

    /// @dev Voting now: a known, non-cancelled proposal in its week (start <= t < end).
    function _isVoting(ProposalData storage p) private view returns (bool) {
        uint256 b = p.epoch;
        return b != 0 && !p.cancelled && _week() == b;
    }

    /// @dev §19.4: Cancelled > Upcoming (t < start) > Voting (t < end) > Passed | Failed.
    ///      After the close nothing writes E, I, Y or N (V6), so the outcome is final (V7).
    function _state(ProposalData storage p) private view returns (ProposalState) {
        if (p.cancelled) return ProposalState.Cancelled;
        uint256 c = _week();
        uint256 b = p.epoch;
        if (c < b) return ProposalState.Upcoming;
        if (c == b) return ProposalState.Voting; // no early decision (MarketDAO PoC3)
        bool passed = _passes(p.eligibleTotal, p.yes, p.no, p.quorumBps, p.approvalBps); // the copy (B8)
        return passed ? ProposalState.Passed : ProposalState.Failed;
    }

    /// @dev The pass rule (§19.5): E > 0, C > 0, C * 10000 >= q * E and Y * 10000 >= a * C,
    ///      with C = Y + N. The only consumer-facing definition; state, tally and mintRequest
    ///      all use it.
    function _passes(uint256 e, uint256 y, uint256 n, uint256 q, uint256 a) internal pure returns (bool) {
        (, bool quorumMet, bool approvalMet) = _thresholds(e, y, n, q, a);
        return quorumMet && approvalMet;
    }

    /// @dev Exact and overflow-free for every uint256 (§19.5): for integers,
    ///      C * 10000 >= X <=> C >= ceil(X / 10000), and mulDiv forms q * E in 512 bits. With
    ///      q, a <= 10000 the ceilings are <= E and <= C, so they always fit. C = Y + N is checked
    ///      arithmetic and Y + N <= I <= E (V1). quorumVotes is the smallest C that meets quorum.
    function _thresholds(uint256 e, uint256 y, uint256 n, uint256 q, uint256 a)
        internal
        pure
        returns (uint256 quorumVotes, bool quorumMet, bool approvalMet)
    {
        uint256 cast = y + n;
        quorumVotes = Math.mulDiv(q, e, BPS, Math.Rounding.Ceil);
        quorumMet = e > 0 && cast > 0 && cast >= quorumVotes;
        approvalMet = cast > 0 && y >= Math.mulDiv(a, cast, BPS, Math.Rounding.Ceil);
    }

    /// @dev The live Treasury, read at the moment of each check (A3).
    function _treasury() private view returns (address) {
        return IHANSTreasurySource(address(hans)).treasury();
    }
}
