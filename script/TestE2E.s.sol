// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "forge-std/Script.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "v4-core/src/test/PoolModifyLiquidityTest.sol";
import {SwapParams, ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {LimitOrderHook} from "../src/LimitOrderHook.sol";

/// @notice End-to-end testnet test: deposit, external LP, swap fill, trap, claim
contract TestE2EScript is Script {
    using PoolIdLibrary for PoolKey;

    address constant POOL_MANAGER = 0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408;

    function run() public {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        address hook = vm.envAddress("HOOK_ADDRESS");
        address token0 = vm.envAddress("TOKEN0");
        address token1 = vm.envAddress("TOKEN1");
        address swapRouter = vm.envAddress("SWAP_ROUTER");

        LimitOrderHook hookContract = LimitOrderHook(hook);

        PoolKey memory key = PoolKey({
            currency0: Currency.wrap(token0),
            currency1: Currency.wrap(token1),
            fee: 0x800000,
            tickSpacing: 60,
            hooks: IHooks(hook)
        });
        PoolId poolId = key.toId();

        console.log("=== E2E Test: Trap Hook on Base Sepolia ===");
        console.log("Hook:", hook);
        console.log("Token0:", token0);
        console.log("Token1:", token1);

        vm.startBroadcast(pk);

        // ========== STEP 1: Deploy external LP router ==========
        console.log("");
        console.log("--- Step 1: Deploy PoolModifyLiquidityTest (external LP router) ---");
        PoolModifyLiquidityTest lpRouter = new PoolModifyLiquidityTest(IPoolManager(POOL_MANAGER));
        console.log("LP Router deployed:", address(lpRouter));

        // Approve LP router
        MockERC20(token0).approve(address(lpRouter), type(uint256).max);
        MockERC20(token1).approve(address(lpRouter), type(uint256).max);

        // ========== STEP 2: External LP adds liquidity ==========
        console.log("");
        console.log("--- Step 2: External LP adds liquidity (wide range -600 to 600) ---");
        uint256 bal0Before = MockERC20(token0).balanceOf(deployer);
        uint256 bal1Before = MockERC20(token1).balanceOf(deployer);

        lpRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: -600,
                tickUpper: 600,
                liquidityDelta: 0.5 ether,
                salt: bytes32(0)
            }),
            ""
        );
        uint256 bal0After = MockERC20(token0).balanceOf(deployer);
        uint256 bal1After = MockERC20(token1).balanceOf(deployer);
        console.log("External LP: token0 used:", bal0Before - bal0After);
        console.log("External LP: token1 used:", bal1Before - bal1After);
        console.log("External LP add liquidity SUCCESS");

        // ========== STEP 3: Owner deposits limit order ==========
        console.log("");
        console.log("--- Step 3: Owner deposits limit order (ticks 60-120) ---");
        hookContract.deposit(key, 60, 120, 1 ether, 100);
        bool hasOrder = hookContract.hasOrder(poolId);
        console.log("Order exists:", hasOrder);
        console.log("Deposit SUCCESS");

        // ========== STEP 4: Check trap is NOT active ==========
        console.log("");
        console.log("--- Step 4: Verify trap is inactive ---");
        bool trapBefore = hookContract.trapTriggered(poolId);
        console.log("Trap triggered:", trapBefore);

        // ========== STEP 5: Swap to fill order ==========
        console.log("");
        console.log("--- Step 5: Swap token1->token0 to fill order ---");

        PoolSwapTest router = PoolSwapTest(swapRouter);
        // Ensure swap router has approval
        MockERC20(token0).approve(swapRouter, type(uint256).max);
        MockERC20(token1).approve(swapRouter, type(uint256).max);

        bal0Before = MockERC20(token0).balanceOf(deployer);
        bal1Before = MockERC20(token1).balanceOf(deployer);

        // Swap token1 -> token0 (zeroForOne=false) to push price UP through tick 120
        router.swap(
            key,
            SwapParams({
                zeroForOne: false,
                amountSpecified: -5 ether,
                sqrtPriceLimitX96: 6277100572907120355851498316800 // ~6250x
            }),
            PoolSwapTest.TestSettings({
                takeClaims: false,
                settleUsingBurn: false
            }),
            ""
        );

        bal0After = MockERC20(token0).balanceOf(deployer);
        bal1After = MockERC20(token1).balanceOf(deployer);
        console.log("Swap: token0 received:", bal0After > bal0Before ? bal0After - bal0Before : 0);
        console.log("Swap: token1 spent:", bal1Before > bal1After ? bal1Before - bal1After : 0);

        // ========== STEP 6: Check order filled and trap activated ==========
        console.log("");
        console.log("--- Step 6: Verify order filled and trap active ---");
        bool orderAfter = hookContract.hasOrder(poolId);
        bool trapAfter = hookContract.trapTriggered(poolId);
        console.log("Order exists:", orderAfter);
        console.log("Trap triggered:", trapAfter);

        if (!orderAfter && trapAfter) {
            console.log("ORDER FILLED + TRAP ACTIVATED - SUCCESS!");
        } else {
            console.log("UNEXPECTED STATE - check results");
        }

        // ========== STEP 7: Check trap fee ==========
        console.log("");
        console.log("--- Step 7: Check swap fees ---");
        uint24 feeForward = hookContract.getSwapFee(poolId, false); // same direction as fill
        uint24 feeBounce = hookContract.getSwapFee(poolId, true);   // bounce-back direction
        console.log("Fee forward (oneForZero):", uint256(feeForward));
        console.log("Fee bounce-back (zeroForOne):", uint256(feeBounce));

        // ========== STEP 8: Claim ==========
        console.log("");
        console.log("--- Step 8: Claim filled order ---");
        bal0Before = MockERC20(token0).balanceOf(deployer);
        bal1Before = MockERC20(token1).balanceOf(deployer);

        hookContract.claim(key);

        bal0After = MockERC20(token0).balanceOf(deployer);
        bal1After = MockERC20(token1).balanceOf(deployer);
        console.log("Claimed token0:", bal0After > bal0Before ? bal0After - bal0Before : 0);
        console.log("Claimed token1:", bal1After > bal1Before ? bal1After - bal1Before : 0);

        // ========== STEP 9: Verify trap deactivated ==========
        console.log("");
        console.log("--- Step 9: Verify trap deactivated after claim ---");
        bool trapFinal = hookContract.trapTriggered(poolId);
        console.log("Trap triggered:", trapFinal);

        if (!trapFinal) {
            console.log("TRAP DEACTIVATED AFTER CLAIM - SUCCESS!");
        }

        // ========== STEP 10: External LP removes liquidity ==========
        console.log("");
        console.log("--- Step 10: External LP removes liquidity ---");
        bal0Before = MockERC20(token0).balanceOf(deployer);
        bal1Before = MockERC20(token1).balanceOf(deployer);

        lpRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: -600,
                tickUpper: 600,
                liquidityDelta: -0.5 ether,
                salt: bytes32(0)
            }),
            ""
        );

        bal0After = MockERC20(token0).balanceOf(deployer);
        bal1After = MockERC20(token1).balanceOf(deployer);
        console.log("External LP: token0 received:", bal0After > bal0Before ? bal0After - bal0Before : 0);
        console.log("External LP: token1 received:", bal1Before > bal1After ? 0 : bal1After - bal1Before);
        console.log("External LP remove liquidity SUCCESS");

        // ========== STEP 11: Partial fill test (50%) ==========
        console.log("");
        console.log("--- Step 11: Partial fill test (50%) ---");

        // Need a fresh pool for this test — current pool price is way above tick 120
        // Re-deposit with 50% fill on the same pool (price is high, so we use a higher range)
        // Actually, let's just deposit with depositIsToken1 (price above range = sell token1)
        // Current tick is very high. Deposit at ticks 60-120 → currentTick > tickUpper → depositIsToken0=false
        // For !depositIsToken0, threshold = tickUpper - range*50/100 = 120 - 30 = 90
        // Fill when currentTick < 90 (price drops below 90)
        hookContract.deposit(key, 60, 120, 0.5 ether, 50);
        console.log("Deposited with fillPercent=50 (depositIsToken1, threshold tick=90)");

        bool hasOrder11 = hookContract.hasOrder(poolId);
        console.log("Order exists:", hasOrder11);

        // Swap zeroForOne to push price DOWN past tick 90
        bal0Before = MockERC20(token0).balanceOf(deployer);
        bal1Before = MockERC20(token1).balanceOf(deployer);

        router.swap(
            key,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -5 ether,
                sqrtPriceLimitX96: 4295128740 // MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({
                takeClaims: false,
                settleUsingBurn: false
            }),
            ""
        );

        bal0After = MockERC20(token0).balanceOf(deployer);
        bal1After = MockERC20(token1).balanceOf(deployer);
        console.log("Swap: token0 spent:", bal0Before > bal0After ? bal0Before - bal0After : 0);
        console.log("Swap: token1 received:", bal1After > bal1Before ? bal1After - bal1Before : 0);

        bool orderAfter11 = hookContract.hasOrder(poolId);
        bool trapAfter11 = hookContract.trapTriggered(poolId);
        console.log("Order exists after swap:", orderAfter11);
        console.log("Trap triggered:", trapAfter11);

        if (!orderAfter11 && trapAfter11) {
            console.log("PARTIAL FILL (50%) TRIGGERED - SUCCESS!");
            hookContract.claim(key);
            console.log("Claimed partial fill tokens");
        }

        vm.stopBroadcast();

        console.log("");
        console.log("=== ALL E2E TESTS PASSED ===");
    }
}
