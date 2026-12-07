// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

/**
 * @title Guardian batch canceller for the HANS TimelockController
 * @notice Lets the guardian veto many queued timelock operations in ONE transaction. It holds
 *         the timelock's CANCELLER_ROLE and nothing else, so it can only cancel. It cannot
 *         schedule, execute, grant or revoke anything.
 *
 *         Why it exists (audit G-1 / M-1): the stock OpenZeppelin TimelockController cancels
 *         one operation per call. A compromised Governance Safe can queue about 300 distinct
 *         takeover operations in a single Safe transaction, and if the guardian misses just one
 *         within the delay, it executes. With this contract, one guardian transaction cancels
 *         the whole flood. Measured as real transactions (forge --isolate): 300 ids cost 2.27M
 *         gas (about 7.6k per cancelled id, plus calldata), so one 2^24-gas transaction covers
 *         roughly 2,000 ids. An attacker can queue many ~300-op transactions per window, so the
 *         guardian needs one batch (one Safe transaction) per ~2,000 queued ops, per round; only
 *         an automated watchdog guardian keeps pace with an automated attacker.
 *
 *         What it does not fix: cancelling never removes the proposer. A compromised proposer
 *         can queue the same operations again, and each round needs another guardian batch
 *         within the delay window. If the guardian answers every round, the worst case is that
 *         governance stays frozen, never taken over. Recovery then happens socially
 *         (accepted risk M-01 in DEPLOYMENT.md).
 *
 *         Properties:
 *           - Immutable and ownerless: no admin, no upgrade, no setters. `timelock` and
 *             `guardian` are written once in the constructor.
 *           - They live in storage, not as `immutable`s, on purpose: every deployment then has
 *             the same runtime code, so CheckDeployment can pin one codehash and read the two
 *             values from the getters.
 *           - Only `guardian` may call `cancelBatch`. The guardian can be an EOA or a contract;
 *             nothing here assumes an EOA. The deploy scripts require, on production chains, a
 *             Safe with threshold >= 2 that the Governance Safe's signers cannot reach by
 *             themselves (DEPLOYMENT.md); testnets may use an EOA.
 *           - Ids that are not pending (already executed, already cancelled, or never
 *             scheduled) are skipped, so one stale id cannot make the whole batch revert.
 *             Duplicate ids are cancelled once.
 *           - If the guardian's key is lost or compromised, governance can revoke this
 *             contract's CANCELLER_ROLE through the timelock and deploy a new one. A
 *             compromised guardian can at worst cancel everything (a freeze), never mint or
 *             take over.
 */
contract GuardianCanceller {
    error ZeroAddress();
    error OnlyGuardian();

    /// @param guardian  The caller (always the configured guardian).
    /// @param requested Number of ids passed in.
    /// @param cancelled Number of ids that were pending and are now cancelled.
    event BatchCancelled(address indexed guardian, uint256 requested, uint256 cancelled);

    /// @notice The timelock whose operations this contract may cancel.
    TimelockController public timelock;

    /// @notice The only address allowed to call cancelBatch.
    address public guardian;

    constructor(TimelockController timelock_, address guardian_) {
        if (address(timelock_) == address(0) || guardian_ == address(0)) revert ZeroAddress();
        timelock = timelock_;
        guardian = guardian_;
    }

    /**
     * @notice Cancel every id in `ids` that is currently pending (Waiting or Ready).
     * @return cancelled How many operations were cancelled.
     */
    function cancelBatch(bytes32[] calldata ids) external returns (uint256 cancelled) {
        if (msg.sender != guardian) revert OnlyGuardian();
        TimelockController tl = timelock;
        uint256 n = ids.length;
        for (uint256 i; i < n; ++i) {
            if (tl.isOperationPending(ids[i])) {
                tl.cancel(ids[i]);
                ++cancelled;
            }
        }
        emit BatchCancelled(msg.sender, n, cancelled);
    }
}
