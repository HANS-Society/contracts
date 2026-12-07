// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";

/**
 * @title Staked HANS (sHANS)
 * @notice The stake-receipt token of the HANS network state. Minted only by
 *         the HANSStaking contract when HANS is locked, burned only by it on
 *         withdrawal. Uncapped; transferable; deliberately non-liquid by
 *         design — it represents stake weight (future network distributions
 *         and citizenship eligibility), and it is the claim ticket for the
 *         underlying locked HANS: withdrawing a position burns the exact
 *         amount that position minted.
 *
 *         The minter/burner is fixed forever at deployment: this contract is
 *         created BY the staking contract's constructor, so `staking` is
 *         immutable and can never be migrated, upgraded, or reassigned.
 */
contract StakedHANS is ERC20, ERC20Permit {
    error OnlyStaking();

    /// @notice The one address allowed to mint and burn — the HANSStaking
    ///         contract that deployed this token.
    address public immutable staking;

    constructor() ERC20("Staked HANS", "sHANS") ERC20Permit("Staked HANS") {
        staking = msg.sender;
    }

    modifier onlyStaking() {
        if (msg.sender != staking) revert OnlyStaking();
        _;
    }

    /// @notice Mint stake receipts. Staking contract only.
    function mint(address to, uint256 amount) external onlyStaking {
        _mint(to, amount);
    }

    /// @notice Burn stake receipts from a withdrawing locker. Staking contract
    ///         only, and its single call site burns from the withdrawal's
    ///         msg.sender — the staking contract never burns third parties.
    function burnFrom(address from, uint256 amount) external onlyStaking {
        _burn(from, amount);
    }
}
