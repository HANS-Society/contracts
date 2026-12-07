// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {HANSStakingV3} from "../src/HANSStakingV3.sol";
import {HANSMergeOffers} from "../src/HANSMergeOffers.sol";
import {LeftoverStream} from "../src/LeftoverStream.sol";

/// @notice An example of a proof on your own fork of Base Sepolia (chain 84532).
///         Everything below runs in Forge's local copy of the chain: the fork only reads state
///         from the RPC endpoint, and no transaction is ever sent to the live network.
///
///         Run: forge test --match-path test/ForkExample.t.sol -vv
///         The public endpoint is used unless BASE_SEPOLIA_RPC_URL names another one.
contract ForkExampleTest is Test {
    // The deployed contracts (README.md lists them all).
    IERC20 constant HANS = IERC20(0x3DA6cdd2fa0966439C40e18ad8cb91FFA399FF7B);
    HANSStakingV3 constant STAKING = HANSStakingV3(0x55Db3F217DCBC7Ee18015069f6dbB8C06c9FAe1f);
    IERC20 constant SHANS = IERC20(0xfCa08867206b2729E0B3518f2C82167eCDdDF274);
    LeftoverStream constant STREAM = LeftoverStream(0x392808E735663C14C527ED284aD503368379f93b);
    HANSMergeOffers constant OFFERS = HANSMergeOffers(0x50aE9bcbcbE77A1e3B76B452940be0cf0Dc765D6);

    function setUp() public {
        vm.createSelectFork(vm.envOr("BASE_SEPOLIA_RPC_URL", string("https://sepolia.base.org")));
        assertEq(block.chainid, 84532, "not a Base Sepolia fork");
    }

    /// Reading state: the contracts are wired to each other as the README says.
    function test_wiring() public view {
        assertEq(address(STAKING.hans()), address(HANS));
        assertEq(address(STAKING.sHans()), address(SHANS));
        assertEq(address(OFFERS.staking()), address(STREAM));
        assertEq(address(STREAM.staking()), address(STAKING));
        assertEq(STAKING.EPOCH(), 1 weeks);
    }

    /// The shape of a proof: an input, the answer the code should give, the answer it gives.
    /// Input: a new holder locks 1,000 HANS for 52 weeks, then leaves early before the term starts.
    /// Should: the early-exit charge is 10% at or before the start, so 900 HANS come back and the
    ///         receipt (sHANS) is burned.
    function test_earlyExitBeforeStartReturnsNinetyPercent() public {
        address holder = makeAddr("holder");
        uint256 amount = 1_000e18;
        deal(address(HANS), holder, amount); // fork-only balance

        vm.startPrank(holder);
        HANS.approve(address(STAKING), amount);
        uint256 id = STAKING.lock(amount, 52);
        assertEq(SHANS.balanceOf(holder), STAKING.previewSHans(amount, 52), "receipt minted");

        STAKING.earlyWithdraw(id);
        vm.stopPrank();

        assertEq(HANS.balanceOf(holder), 900e18, "should get 90% back");
        assertEq(SHANS.balanceOf(holder), 0, "receipt burned");
    }
}
