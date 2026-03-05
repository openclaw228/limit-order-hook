// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "forge-std/Script.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {LimitOrderHook} from "../src/LimitOrderHook.sol";

contract DepositScript is Script {
    address constant POOL_MANAGER = 0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408;

    function run() public {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address hook = vm.envAddress("HOOK_ADDRESS");
        address token0 = vm.envAddress("TOKEN0");
        address token1 = vm.envAddress("TOKEN1");

        console.log("=== Deposit (Create Limit Order) ===");

        PoolKey memory poolKey = PoolKey({
            currency0: Currency.wrap(token0),
            currency1: Currency.wrap(token1),
            fee: 0x800000, // DYNAMIC_FEE_FLAG
            tickSpacing: 60,
            hooks: IHooks(hook)
        });

        // Deposit at ticks 60-120 (above current price 1:1 at tick 0)
        // Since current tick (0) < tickLower (60), depositIsToken0 = true
        // We're depositing token0 and want to receive token1 when price moves up
        int24 tickLower = 60;
        int24 tickUpper = 120;
        uint128 liquidity = 1 ether;
        uint8 fillPercent = uint8(vm.envOr("FILL_PERCENT", uint256(100)));

        console.log("Tick range: 60 - 120 (above current price)");
        console.log("Depositing token0, will receive token1 when filled");
        console.log("Fill percent:", uint256(fillPercent));

        vm.startBroadcast(deployerPrivateKey);
        LimitOrderHook(hook).deposit(poolKey, tickLower, tickUpper, liquidity, fillPercent);
        vm.stopBroadcast();

        console.log("Deposit complete! Limit order is active.");
    }
}
