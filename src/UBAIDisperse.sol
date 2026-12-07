// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @title UBAI Disperse — atomic multi-recipient payout
 * @notice Lets the bounty distributor pay a claimant AND their referrer in a
 *         single transaction. Stateless and ownerless: it holds nothing and
 *         can only move tokens the CALLER has approved, from the caller, to
 *         the recipients the caller names. A bug here cannot touch anyone
 *         else's funds and there is no admin to compromise.
 */
contract UBAIDisperse {
    using SafeERC20 for IERC20;

    error LengthMismatch();
    error ZeroRecipient();
    error ZeroAmount();

    event Dispersed(address indexed token, address indexed from, uint256 recipients, uint256 total);

    function disperse(IERC20 token, address[] calldata recipients, uint256[] calldata amounts) external {
        if (recipients.length != amounts.length || recipients.length == 0) revert LengthMismatch();
        uint256 total;
        for (uint256 i = 0; i < recipients.length; i++) {
            if (recipients[i] == address(0)) revert ZeroRecipient();
            if (amounts[i] == 0) revert ZeroAmount();
            total += amounts[i];
            token.safeTransferFrom(msg.sender, recipients[i], amounts[i]);
        }
        emit Dispersed(address(token), msg.sender, recipients.length, total);
    }
}
