// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "forge-std/Script.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {LimitOrderHook} from "../src/LimitOrderHook.sol";

/// @notice Deploy script — only deploys the hook contract (no pool initialization)
/// Set env vars: PRIVATE_KEY, POOL_MANAGER
/// Pools should be created separately via UI or initializePool script
contract DeployMainnetScript is Script {
    // Required hook flags (includes BEFORE_SWAP for dynamic fee trap)
    uint160 constant REQUIRED_FLAGS = uint160(
        Hooks.AFTER_INITIALIZE_FLAG |
        Hooks.BEFORE_ADD_LIQUIDITY_FLAG |
        Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG |
        Hooks.BEFORE_SWAP_FLAG |
        Hooks.AFTER_SWAP_FLAG
    );
    uint160 constant FLAG_MASK = 0x3FFF;

    function run() public {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerPrivateKey);
        address poolManager = vm.envAddress("POOL_MANAGER");

        console.log("=== Hook Deployment ===");
        console.log("Deployer:", deployer);
        console.log("PoolManager:", poolManager);

        // Mine CREATE2 salt
        bytes memory creationCode = abi.encodePacked(
            type(LimitOrderHook).creationCode,
            abi.encode(poolManager, deployer)
        );
        bytes32 initCodeHash = keccak256(creationCode);

        bytes32 salt;
        address hookAddress;
        bool found = false;
        for (uint256 i = 0; i < 500000; i++) {
            salt = bytes32(i);
            hookAddress = vm.computeCreate2Address(salt, initCodeHash);
            if (uint160(hookAddress) & FLAG_MASK == REQUIRED_FLAGS) {
                found = true;
                break;
            }
        }
        require(found, "Failed to find valid salt");
        console.log("Salt:", uint256(salt));
        console.log("Hook address:", hookAddress);

        vm.startBroadcast(deployerPrivateKey);

        // Deploy hook
        LimitOrderHook hook = new LimitOrderHook{salt: salt}(
            IPoolManager(poolManager),
            deployer
        );
        require(address(hook) == hookAddress, "Address mismatch");
        console.log("Hook deployed:", address(hook));

        vm.stopBroadcast();

        console.log("");
        console.log("=== DONE ===");
        console.log("HOOK_ADDRESS=", address(hook));
    }
}
