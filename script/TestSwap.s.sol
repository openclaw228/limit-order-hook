// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "forge-std/Script.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {LimitOrderHook} from "../src/LimitOrderHook.sol";

contract TestSwapScript is Script {
    function run() public {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address hook = vm.envAddress("HOOK_ADDRESS");
        address token0 = vm.envAddress("TOKEN0");
        address token1 = vm.envAddress("TOKEN1");
        address swapRouter = vm.envAddress("SWAP_ROUTER");

        console.log("=== Swap (Trigger Limit Order Fill) ===");

        PoolKey memory poolKey = PoolKey({
            currency0: Currency.wrap(token0),
            currency1: Currency.wrap(token1),
            fee: 0x800000, // DYNAMIC_FEE_FLAG
            tickSpacing: 60,
            hooks: IHooks(hook)
        });

        // Swap token1 -> token0 (zeroForOne=false) to push price UP through our range
        // This will trigger the limit order fill in afterSwap
        SwapParams memory params = SwapParams({
            zeroForOne: false,
            amountSpecified: -10 ether, // exact input: 10 token1
            sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
        });

        PoolSwapTest.TestSettings memory settings = PoolSwapTest.TestSettings({
            takeClaims: false,
            settleUsingBurn: false
        });

        console.log("Swapping 10 token1 -> token0 (pushing price up)...");

        vm.startBroadcast(deployerPrivateKey);
        PoolSwapTest(swapRouter).swap(poolKey, params, settings, "");
        vm.stopBroadcast();

        PoolId poolId = PoolIdLibrary.toId(poolKey);
        bool orderExists = LimitOrderHook(hook).hasOrder(poolId);
        console.log("Order still active:", orderExists);

        if (!orderExists) {
            console.log("Limit order FILLED! Run Claim.s.sol to withdraw tokens.");
        } else {
            console.log("Price did not move through range. Try a larger swap.");
        }
    }
}
