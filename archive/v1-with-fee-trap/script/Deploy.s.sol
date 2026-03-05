// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "forge-std/Script.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {LimitOrderHook} from "../src/LimitOrderHook.sol";

contract DeployScript is Script {
    // Base Sepolia PoolManager
    address constant POOL_MANAGER = 0x05E73354cFDd6745C338b50BcFDfA3Aa6fA03408;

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

        console.log("=== Multi-Pool Limit Order Hook Deployment ===");
        console.log("Deployer:", deployer);
        console.log("PoolManager:", POOL_MANAGER);

        vm.startBroadcast(deployerPrivateKey);

        // 1. Deploy test tokens
        MockERC20 tokenA = new MockERC20("LimitTest USD", "ltUSD", 18);
        MockERC20 tokenB = new MockERC20("LimitTest ETH", "ltETH", 18);

        address token0 = address(tokenA) < address(tokenB) ? address(tokenA) : address(tokenB);
        address token1 = address(tokenA) < address(tokenB) ? address(tokenB) : address(tokenA);

        console.log("Token0:", token0);
        console.log("Token1:", token1);

        // 2. Mine CREATE2 salt for correct hook address flags
        bytes memory creationCode = abi.encodePacked(
            type(LimitOrderHook).creationCode,
            abi.encode(POOL_MANAGER, deployer)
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
        require(found, "Failed to find valid salt in 500k iterations");
        console.log("Salt found:", uint256(salt));
        console.log("Hook address will be:", hookAddress);

        // 3. Deploy hook via CREATE2
        LimitOrderHook hook = new LimitOrderHook{salt: salt}(
            IPoolManager(POOL_MANAGER),
            deployer
        );
        require(address(hook) == hookAddress, "Hook address mismatch!");
        console.log("Hook deployed:", address(hook));

        // 4. Deploy PoolSwapTest for testing
        PoolSwapTest swapRouter = new PoolSwapTest(IPoolManager(POOL_MANAGER));
        console.log("SwapRouter deployed:", address(swapRouter));

        // 5. Initialize pool via hook.initializePool()
        PoolKey memory poolKey = PoolKey({
            currency0: Currency.wrap(token0),
            currency1: Currency.wrap(token1),
            fee: 0x800000, // DYNAMIC_FEE_FLAG
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });

        uint160 sqrtPriceX96 = 79228162514264337593543950336; // price 1:1
        int24 tick = hook.initializePool(poolKey, sqrtPriceX96);
        console.log("Pool initialized at tick:", uint256(int256(tick)));

        // 6. Mint test tokens
        MockERC20(token0).mint(deployer, 100 ether);
        MockERC20(token1).mint(deployer, 100 ether);
        console.log("Minted 100 of each token to deployer");

        // 7. Approvals
        MockERC20(token0).approve(address(hook), type(uint256).max);
        MockERC20(token1).approve(address(hook), type(uint256).max);
        MockERC20(token0).approve(address(swapRouter), type(uint256).max);
        MockERC20(token1).approve(address(swapRouter), type(uint256).max);
        console.log("Approvals set");

        vm.stopBroadcast();

        console.log("");
        console.log("=== SAVE THESE TO .env ===");
        console.log("HOOK_ADDRESS=", address(hook));
        console.log("TOKEN0=", token0);
        console.log("TOKEN1=", token1);
        console.log("SWAP_ROUTER=", address(swapRouter));
    }
}
