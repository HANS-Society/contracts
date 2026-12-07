// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @dev Ballot choices passed through HANSStakingV3.claimBallots to IHANSVotingIssuer.issue,
///      one per proposal of the claim's voting week, in `proposalsIn(epoch, i)` order
///      (docs/GOVERNANCE_V3_DESIGN.md §12.3).
uint8 constant BALLOT_CHOICE_KEEP = 0; // mint the ballots to the owner (tradeable, castable later)
uint8 constant BALLOT_CHOICE_YES = 1; // tally YES directly; no ballot is minted ("Claim & vote")
uint8 constant BALLOT_CHOICE_NO = 2; // tally NO directly; no ballot is minted ("Claim & vote")

/**
 * @title IHANSVotingIssuer
 * @notice The part of HANSVoting that HANSStakingV3 relies on. Staking makes exactly one call
 *         into it: `issue`, as the last step of `claimBallots`, after it has verified the
 *         claimer's positions, set their voting holds and recorded their claim for the week.
 *         The two views exist for UIs and for staking-side previews; staking never reads
 *         voting state in a state-changing path.
 *
 *         Protocol (normative; GOVERNANCE_V3_DESIGN.md §12):
 *           - Only the staking contract that is bound to this voting contract may call `issue`
 *             (voting checks msg.sender == its immutable staking).
 *           - `epoch` is always the current week: staking passes its lastEpoch right after a full
 *             checkpoint, so epoch == block.timestamp / staking.EPOCH(), and
 *             staking.eligibleAt(epoch) is already recorded. It is also the week the claimer
 *             named in claimBallots, and this contract is the voting contract the claimer named:
 *             staking rejects a claim that lands in any other week, or after a setVoting replaced
 *             the contract it names, so `choices` always refer to the proposals the claimer
 *             signed for.
 *           - `amount` > 0 is the exact sum of the claimed positions' snapshot eligibility for
 *             that week; across all calls for one week it never exceeds staking.eligibleAt(epoch).
 *           - `choices.length` must equal proposalCountIn(epoch); choices[i] (KEEP/YES/NO) applies
 *             to proposalsIn(epoch, i). Voting validates the choices and reverts if the week has
 *             no live (non-cancelled) proposal.
 *           - `issue` must not call any state-changing staking function (staking holds its
 *             reentrancy lock during the call, so such a call reverts); staking views are safe.
 *           - Any revert in `issue` (including an ERC-1155 receiver rejecting the mint) reverts
 *             the whole claim: holds, claim records and issuance roll back together.
 */
interface IHANSVotingIssuer {
    /// @notice Issue `amount` ballots of every live proposal of voting week `epoch` to `owner`,
    ///         casting or minting per `choices`. Callable only by the bound staking contract.
    function issue(address owner, uint256 epoch, uint256 amount, uint8[] calldata choices) external;

    /// @notice Number of proposals (including cancelled ones) whose voting week is `epoch`.
    function proposalCountIn(uint256 epoch) external view returns (uint256);

    /// @notice The `index`-th proposal id whose voting week is `epoch` (creation order).
    function proposalsIn(uint256 epoch, uint256 index) external view returns (uint256 proposalId);
}
