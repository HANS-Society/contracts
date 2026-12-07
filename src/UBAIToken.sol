// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Burnable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/**
 * @title UBAI Token
 * @notice UBAI — the contribution-points token of HANS Society, earned through
 *         bounties on earn.joinhans.io and periodically swappable for HANS via
 *         fixed-rate merge offers (oldToken = UBAI on HANSMergeOffers).
 *
 *         Byte-for-byte the audited HANSToken with only the name/symbol strings
 *         changed — same timelock owner, same treasury-only minting, same
 *         guardian veto path, same absence of every other power.
 *
 *         Design principles (deliberately minimal — every power excluded on purpose):
 *           - Non-upgradeable. No proxy. The rules below can never be changed.
 *           - Uncapped supply, but minting is gated exclusively by the contract
 *             owner, which is an OpenZeppelin TimelockController (72h public
 *             delay) controlled by the HANS Governance Safe (3-of-5). A separate
 *             guardian key holds the timelock's CANCELLER role and can veto any
 *             queued mint during the delay window, but can never initiate one.
 *           - Newly minted tokens can ONLY go to the treasury address. The mint
 *             function takes no recipient parameter.
 *           - Every mint carries a memoHash: the keccak256 hash of the published
 *             acquisition memo authorizing it (the HANS merger "KOL payback"
 *             analysis). This permanently links each mint to a public document.
 *           - No pause, no blacklist, no transfer tax, no rebase, no privileged
 *             transfers, no votes (governance weight lives in sHANS, not HANS).
 *           - ERC20Permit (EIP-2612) for gasless approvals in the staking UX.
 *           - ERC20Burnable so buyback-and-burn genuinely reduces totalSupply.
 *
 *         Future governance path (requires NO change to this contract): the
 *         timelock administers its own roles, so PROPOSER can later be granted
 *         to an on-chain Governor contract — proposals that pass a public vote
 *         then queue mints through this same timelock pipeline.
 */
contract UBAIToken is ERC20, ERC20Burnable, ERC20Permit, Ownable2Step {
    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    /// @notice Emitted for every post-genesis mint, linking it to a published
    ///         acquisition memo.
    event MergerMint(address indexed treasury, uint256 amount, bytes32 indexed memoHash);

    /// @notice Emitted when the treasury address changes (timelock-gated).
    event TreasuryUpdated(address indexed previousTreasury, address indexed newTreasury);

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    error ZeroAddress();
    error ZeroAmount();
    error InvalidTreasury();

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    /// @notice The only address newly minted UBAI can ever be sent to.
    ///         Changeable solely by the owner (the timelock), i.e. with a
    ///         3-of-5 approval plus the full public delay.
    address public treasury;

    /// @notice Genesis supply: 1,000,000,000 UBAI.
    uint256 public constant GENESIS_SUPPLY = 1_000_000_000e18;

    // ---------------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------------

    /**
     * @param treasury_ The Treasury Safe (shared with HANS). Receives the 1B genesis supply
     *                  and all future mints.
     * @param timelock_ The TimelockController that owns this contract from the
     *                  first block — no ownership ceremony is ever performed on
     *                  the token itself.
     */
    constructor(address treasury_, address timelock_)
        ERC20("UBAI", "UBAI")
        ERC20Permit("UBAI")
        Ownable(timelock_)
    {
        if (treasury_ == address(0)) revert ZeroAddress();
        // The treasury must be an external account (a Safe) — never the token
        // itself or the timelock, where minted funds would be stranded.
        if (treasury_ == address(this) || treasury_ == timelock_) revert InvalidTreasury();
        treasury = treasury_;
        emit TreasuryUpdated(address(0), treasury_);
        _mint(treasury_, GENESIS_SUPPLY);
    }

    // ---------------------------------------------------------------------
    // Timelock-gated functions
    // ---------------------------------------------------------------------

    /**
     * @notice Mint new UBAI to the treasury. Callable only by the owner (the
     *         TimelockController), meaning every mint has already passed a
     *         3-of-5 Safe approval and the full public timelock delay, during
     *         which the guardian canceller could have vetoed it.
     * @param amount   Amount to mint (18 decimals).
     * @param memoHash keccak256 hash of the published acquisition memo that
     *                 authorizes this mint. Emitted on-chain so every unit of
     *                 supply expansion is publicly attributable to a specific
     *                 governance document.
     */
    function mint(uint256 amount, bytes32 memoHash) external onlyOwner {
        if (amount == 0) revert ZeroAmount();
        emit MergerMint(treasury, amount, memoHash);
        _mint(treasury, amount);
    }

    /**
     * @notice Rotate the treasury address (e.g. migrating to a new Safe).
     *         Timelock-gated: same 3-of-5 + public delay as a mint.
     */
    function setTreasury(address newTreasury) external onlyOwner {
        if (newTreasury == address(0)) revert ZeroAddress();
        if (newTreasury == address(this) || newTreasury == owner()) revert InvalidTreasury();
        emit TreasuryUpdated(treasury, newTreasury);
        treasury = newTreasury;
    }
}
