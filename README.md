# HANS Society contracts

This is the source of HANS Society's smart contracts. They run on the Base Sepolia test network (chain 84532)
and are not yet on a main network. We publish them so that they can be reviewed before they are. The one
exception is the UBAI points token: the same code also runs on Base (chain 8453).

The code at each address below is exactly what this repository builds (immutable values aside).

## Contracts

Base Sepolia (chain 84532):

| Contract | File | Address |
| --- | --- | --- |
| HANS token | `src/HANSToken.sol` | `0x3DA6cdd2fa0966439C40e18ad8cb91FFA399FF7B` |
| Staking (v3) | `src/HANSStakingV3.sol` | `0x55Db3F217DCBC7Ee18015069f6dbB8C06c9FAe1f` |
| sHANS (staking receipt) | `src/StakedHANS.sol` | `0xfCa08867206b2729E0B3518f2C82167eCDdDF274` |
| Leftover stream | `src/LeftoverStream.sol` | `0x392808E735663C14C527ED284aD503368379f93b` |
| Voting | `src/HANSVoting.sol` | `0x2AC196f4f6E20489d803a1505193D65FCafA682D` |
| Ballot market | `src/HANSBallotMarket.sol` | `0x4FFe0BC961644E5712e9BaB5C68a0F2556e69ABC` |
| Mint adapter | `src/HANSMintQueue.sol` | `0x8b13F8f6aae296702277d2c276a607c3E003f562` |
| Guardian canceller | `src/GuardianCanceller.sol` | `0x4825c18957bF74495bC900861c11eA9c520885Ee` |
| Merge offers | `src/HANSMergeOffers.sol` | `0x50aE9bcbcbE77A1e3B76B452940be0cf0Dc765D6` |
| UBAI token | `src/UBAIToken.sol` | `0x291E557D813DdAA9A5F1e14e061860C129D5089e` |
| UBAI disperse | `src/UBAIDisperse.sol` | `0xB3c629A3ff908aCf2ce980E28bfb8A702dE4A7B0` |

Base (chain 8453):

| Contract | File | Address |
| --- | --- | --- |
| UBAI token | `src/UBAIToken.sol` | `0xa40BFC4b5fd203851BE027e18CB1fA498E6f4C29` |

The files in `src/interfaces/` belong to the contracts above. The timelock that owns the HANS token
(`0xb79827304058Ddc7425ae39425A538BDa6Ee93F2`) is OpenZeppelin's `TimelockController`, unchanged: its own code is
library code, but how the contracts above use it is in scope.

## Build

You need [Foundry](https://getfoundry.sh). Forge fetches Solidity 0.8.28 by itself.

```sh
git clone --recurse-submodules https://github.com/HANS-Society/contracts
cd contracts
forge build
forge test
```

`forge test` runs `test/ForkExample.t.sol` on a fork of Base Sepolia made from the public endpoint
`https://sepolia.base.org` (set `BASE_SEPOLIA_RPC_URL` to use another one). To compare the build with a deployed
contract, read its code with `cast code <address> --rpc-url https://sepolia.base.org` and compare it with
`deployedBytecode` in `out/`, leaving out the immutable values (`immutableReferences`).

## How to show a weakness

Write a test in `test/` that runs on your own fork, as `test/ForkExample.t.sol` does. A good proof gives three
things:

1. the input: the smallest set of calls that shows the weakness;
2. the answer the code should give;
3. the answer it gives.

Then say what the weakness would allow: who could do what, and to whose funds or votes.

## Nothing is sent to the live contracts

A fork runs on your own machine: it reads the chain's state and sends nothing. Do not send any transaction to the
contracts above to check a weakness, on the test network or on Base. A test on your fork is all a report needs.

## Report privately

Write `report.md` with these headings, each filled in: Target, What is wrong, What it would allow, Steps, Proof
(your test in full, or the input and the two answers). Then send it privately; only HANS Society can read it:

```sh
gh api -X POST repos/HANS-Society/bounty/security-advisories/reports -f summary="<the weakness in one line>" -F description=@report.md --jq .html_url
```

If `gh` refuses, send the same report with the form at https://github.com/HANS-Society/bounty/security/advisories/new.
Keep it private until HANS Society marks it fixed: not in an issue, a pull request, a post or a chat. The rules and
rewards of the daily review are in https://app.joinhans.io/factory/bounty/security.txt.

## Out of scope

- The libraries' own code (`lib/forge-std`, `lib/openzeppelin-contracts`, the timelock's code included).
- The Safes (the multisig wallets that hold roles or funds).
- Anything not in the tables above, such as `src/HANSStaking.sol`, the earlier staking version that is no longer
  used, retired deployments, the website and other services.

## Licence

Each source file states its licence (MIT) in its first line.
