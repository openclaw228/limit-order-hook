// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "forge-std/Script.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LimitOrderHook} from "../src/LimitOrderHook.sol";

contract ClaimScript is Script {
    function run() public {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerPrivateKey);
        address hook = vm.envAddress("HOOK_ADDRESS");
        address token0 = vm.envAddress("TOKEN0");
        address token1 = vm.envAddress("TOKEN1");

        console.log("=== Claim Filled Order Tokens ===");

        uint256 balance0Before = IERC20(token0).balanceOf(deployer);
        uint256 balance1Before = IERC20(token1).balanceOf(deployer);

        PoolKey memory poolKey = PoolKey({
            currency0: Currency.wrap(token0),
            currency1: Currency.wrap(token1),
            fee: 0x800000, // DYNAMIC_FEE_FLAG
            tickSpacing: 60,
            hooks: IHooks(hook)
        });

        vm.startBroadcast(deployerPrivateKey);
        LimitOrderHook(hook).claim(poolKey);
        vm.stopBroadcast();

        uint256 balance0After = IERC20(token0).balanceOf(deployer);
        uint256 balance1After = IERC20(token1).balanceOf(deployer);

        console.log("Token0 received:", balance0After - balance0Before);
        console.log("Token1 received:", balance1After - balance1Before);
        console.log("Claim complete!");
    }
}
