// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "v4-core/src/PoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "v4-core/src/test/PoolModifyLiquidityTest.sol";
import {LimitOrderHook} from "../src/LimitOrderHook.sol";

contract LimitOrderHookTest is Test {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;

    PoolManager manager;
    PoolSwapTest swapRouter;
    PoolModifyLiquidityTest modifyLiquidityRouter;
    LimitOrderHook hook;

    MockERC20 token0;
    MockERC20 token1;
    MockERC20 token2; // for multi-pool tests
    Currency currency0;
    Currency currency1;
    Currency currency2;
    PoolKey poolKey;
    PoolKey poolKey2;

    address owner = address(0xBEEF);
    address swapper = address(0xCAFE);

    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336; // sqrt(1) * 2^96

    function setUp() public {
        manager = new PoolManager(address(this));
        swapRouter = new PoolSwapTest(manager);
        modifyLiquidityRouter = new PoolModifyLiquidityTest(manager);

        // Deploy and sort tokens
        token0 = new MockERC20("Token0", "TK0", 18);
        token1 = new MockERC20("Token1", "TK1", 18);
        token2 = new MockERC20("Token2", "TK2", 18);

        if (address(token0) > address(token1)) {
            (token0, token1) = (token1, token0);
        }
        currency0 = Currency.wrap(address(token0));
        currency1 = Currency.wrap(address(token1));
        currency2 = Currency.wrap(address(token2));

        // Deploy hook at correct flag address (now includes BEFORE_SWAP_FLAG)
        uint160 flags = uint160(
            Hooks.AFTER_INITIALIZE_FLAG |
            Hooks.AFTER_SWAP_FLAG |
            Hooks.BEFORE_ADD_LIQUIDITY_FLAG |
            Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG |
            Hooks.BEFORE_SWAP_FLAG
        );
        address hookAddr = address(flags);
        deployCodeTo(
            "LimitOrderHook.sol",
            abi.encode(address(manager), owner),
            hookAddr
        );
        hook = LimitOrderHook(hookAddr);

        // Pool 1: token0/token1 with dynamic fee
        poolKey = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        manager.initialize(poolKey, SQRT_PRICE_1_1);

        // Pool 2: sorted pair with token2
        Currency c0_2;
        Currency c1_2;
        if (address(token0) < address(token2)) {
            c0_2 = currency0;
            c1_2 = currency2;
        } else {
            c0_2 = currency2;
            c1_2 = currency0;
        }
        poolKey2 = PoolKey({
            currency0: c0_2,
            currency1: c1_2,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
        manager.initialize(poolKey2, SQRT_PRICE_1_1);

        // Mint tokens to all actors
        token0.mint(owner, 1000 ether);
        token1.mint(owner, 1000 ether);
        token2.mint(owner, 1000 ether);
        token0.mint(swapper, 1000 ether);
        token1.mint(swapper, 1000 ether);
        token2.mint(swapper, 1000 ether);
        token0.mint(address(this), 1000 ether);
        token1.mint(address(this), 1000 ether);
        token2.mint(address(this), 1000 ether);

        // Approvals: test contract
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);
        token2.approve(address(swapRouter), type(uint256).max);
        token0.approve(address(modifyLiquidityRouter), type(uint256).max);
        token1.approve(address(modifyLiquidityRouter), type(uint256).max);
        token2.approve(address(modifyLiquidityRouter), type(uint256).max);

        // Approvals: owner
        vm.startPrank(owner);
        token0.approve(address(hook), type(uint256).max);
        token1.approve(address(hook), type(uint256).max);
        token2.approve(address(hook), type(uint256).max);
        token0.approve(address(manager), type(uint256).max);
        token1.approve(address(manager), type(uint256).max);
        token2.approve(address(manager), type(uint256).max);
        vm.stopPrank();

        // Approvals: swapper
        vm.startPrank(swapper);
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);
        token2.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    // ========== Basic Tests ==========

    function test_deposit() public {
        vm.prank(owner);
        hook.deposit(poolKey, 60, 120, 1 ether, 100);

        assertTrue(hook.hasOrder(poolKey.toId()));
        (int24 tickLower, int24 tickUpper, bool exists,,) = hook.orders(poolKey.toId());
        assertEq(tickLower, 60);
        assertEq(tickUpper, 120);
        assertTrue(exists);
    }

    function test_deposit_onlyOwner() public {
        vm.prank(swapper);
        vm.expectRevert(LimitOrderHook.NotOwner.selector);
        hook.deposit(poolKey, 60, 120, 1 ether, 100);
    }

    function test_deposit_duplicate_reverts() public {
        vm.prank(owner);
        hook.deposit(poolKey, 60, 120, 1 ether, 100);

        vm.prank(owner);
        vm.expectRevert(LimitOrderHook.PositionExists.selector);
        hook.deposit(poolKey, 60, 120, 1 ether, 100);
    }

    function test_swap_triggers_withdrawal() public {
        vm.prank(owner);
        hook.deposit(poolKey, 60, 120, 1 ether, 100);

        assertTrue(hook.hasOrder(poolKey.toId()));
        (,,, bool depositIsToken0,) = hook.orders(poolKey.toId());
        assertTrue(depositIsToken0);
        uint256 ownerToken1Before = token1.balanceOf(owner);

        // Swap token1 -> token0 (push price UP through our range)
        PoolSwapTest.TestSettings memory settings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});

        vm.prank(swapper);
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: false,
                amountSpecified: -10 ether,
                sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
            }),
            settings,
            ""
        );

        (, int24 tickAfter,,) = IPoolManager(manager).getSlot0(poolKey.toId());
        (, int24 tu,,,) = hook.orders(poolKey.toId());

        if (tickAfter >= tu) {
            assertFalse(hook.hasOrder(poolKey.toId()), "Position should be cleared");

            // Claim ERC-6909 -> ERC-20
            vm.prank(owner);
            hook.claim(poolKey);

            uint256 ownerToken1After = token1.balanceOf(owner);
            assertGt(ownerToken1After, ownerToken1Before, "Owner should have received token1");
        }
    }

    function test_withdraw() public {
        vm.prank(owner);
        hook.deposit(poolKey, 60, 120, 1 ether, 100);

        uint256 ownerToken1Before = token1.balanceOf(owner);

        vm.prank(owner);
        hook.withdraw(poolKey);

        assertFalse(hook.hasOrder(poolKey.toId()));
        uint256 ownerToken1After = token1.balanceOf(owner);
        assertGe(ownerToken1After, ownerToken1Before, "Owner should get tokens back");
    }

    function test_withdraw_onlyOwner() public {
        vm.prank(owner);
        hook.deposit(poolKey, 60, 120, 1 ether, 100);

        vm.prank(swapper);
        vm.expectRevert(LimitOrderHook.NotOwner.selector);
        hook.withdraw(poolKey);
    }

    function test_external_liquidity_add_allowed() public {
        // External LPs can now add liquidity (pool is open)
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower: -120,
                tickUpper: 120,
                liquidityDelta: 1 ether,
                salt: bytes32(0)
            }),
            ""
        );
        // Should not revert
    }

    function test_setOwner() public {
        address newOwner = address(0xDEAD);
        vm.prank(owner);
        hook.setOwner(newOwner);
        assertEq(hook.owner(), newOwner);
    }

    function test_setOwner_onlyOwner() public {
        vm.prank(swapper);
        vm.expectRevert(LimitOrderHook.NotOwner.selector);
        hook.setOwner(swapper);
    }

    // ========== Multi-Pool Tests ==========

    function test_multi_pool_independent_orders() public {
        vm.prank(owner);
        hook.deposit(poolKey, 60, 120, 1 ether, 100);

        vm.prank(owner);
        hook.deposit(poolKey2, 60, 120, 1 ether, 100);

        assertTrue(hook.hasOrder(poolKey.toId()));
        assertTrue(hook.hasOrder(poolKey2.toId()));

        // Withdraw from pool 1 only
        vm.prank(owner);
        hook.withdraw(poolKey);

        assertFalse(hook.hasOrder(poolKey.toId()));
        assertTrue(hook.hasOrder(poolKey2.toId()), "Pool 2 order should still exist");
    }

    function test_pool_tracking() public {
        // setUp initializes 2 pools
        assertEq(hook.getPoolCount(), 2);
    }

    function test_initializePool() public {
        MockERC20 token3 = new MockERC20("Token3", "TK3", 18);

        Currency c0;
        Currency c1;
        if (address(token0) < address(token3)) {
            c0 = Currency.wrap(address(token0));
            c1 = Currency.wrap(address(token3));
        } else {
            c0 = Currency.wrap(address(token3));
            c1 = Currency.wrap(address(token0));
        }

        PoolKey memory newKey = PoolKey({
            currency0: c0,
            currency1: c1,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 10,
            hooks: IHooks(address(hook))
        });

        vm.prank(owner);
        int24 tick = hook.initializePool(newKey, SQRT_PRICE_1_1);

        assertEq(hook.getPoolCount(), 3);
        assertEq(tick, 0); // price 1:1 = tick 0
    }

    function test_swap_one_pool_doesnt_affect_other() public {
        vm.prank(owner);
        hook.deposit(poolKey, 60, 120, 1 ether, 100);

        vm.prank(owner);
        hook.deposit(poolKey2, 60, 120, 1 ether, 100);

        // Swap on pool 1 to trigger fill
        PoolSwapTest.TestSettings memory settings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});

        vm.prank(swapper);
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: false,
                amountSpecified: -10 ether,
                sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
            }),
            settings,
            ""
        );

        // Pool 1 order should be filled, pool 2 untouched
        assertFalse(hook.hasOrder(poolKey.toId()), "Pool 1 order should be filled");
        assertTrue(hook.hasOrder(poolKey2.toId()), "Pool 2 order should still exist");
    }

    // ========== Trap Tests ==========

    function _depositAndFill() internal {
        vm.prank(owner);
        hook.deposit(poolKey, 60, 120, 1 ether, 100);

        PoolSwapTest.TestSettings memory settings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});

        vm.prank(swapper);
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: false,
                amountSpecified: -10 ether,
                sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
            }),
            settings,
            ""
        );
    }

    function test_trap_activates_on_fill() public {
        _depositAndFill();

        assertFalse(hook.hasOrder(poolKey.toId()), "Order should be cleared");
        assertTrue(hook.trapTriggered(poolKey.toId()), "Trap should be activated");
        assertTrue(hook.filledDepositWasToken0(poolKey.toId()), "Should record token0 deposit");
    }

    function test_claim_resets_trap() public {
        _depositAndFill();

        assertTrue(hook.trapTriggered(poolKey.toId()));

        vm.prank(owner);
        hook.claim(poolKey);

        assertFalse(hook.trapTriggered(poolKey.toId()), "Trap should be reset after claim");
    }

    function test_deposit_blocked_while_trap_active() public {
        _depositAndFill();

        assertTrue(hook.trapTriggered(poolKey.toId()));

        vm.prank(owner);
        vm.expectRevert(LimitOrderHook.TrapActive.selector);
        hook.deposit(poolKey, 60, 120, 1 ether, 100);
    }

    function test_deposit_allowed_after_claim_resets_trap() public {
        _depositAndFill();

        vm.prank(owner);
        hook.claim(poolKey);

        assertFalse(hook.trapTriggered(poolKey.toId()));

        // Should be able to deposit again
        vm.prank(owner);
        hook.deposit(poolKey, 60, 120, 1 ether, 100);
        assertTrue(hook.hasOrder(poolKey.toId()));
    }

    function test_trap_punitive_fee_on_bounceback() public {
        // Add external LP liquidity so bounce-back swap has something to trade against
        modifyLiquidityRouter.modifyLiquidity(
            poolKey,
            ModifyLiquidityParams({
                tickLower: -887220,
                tickUpper: 887220,
                liquidityDelta: 100 ether,
                salt: bytes32(0)
            }),
            ""
        );

        _depositAndFill();

        assertTrue(hook.trapTriggered(poolKey.toId()));

        // Bounce-back: zeroForOne (price going down) should get punitive fee
        uint256 swapperToken1Before = token1.balanceOf(swapper);

        PoolSwapTest.TestSettings memory settings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});

        vm.prank(swapper);
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: true,
                amountSpecified: -1 ether,
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            settings,
            ""
        );

        uint256 swapperToken1After = token1.balanceOf(swapper);
        uint256 received = swapperToken1After - swapperToken1Before;

        // With 99.9999% fee, should receive almost nothing
        // 1 ether input * 0.000001 = ~1000 wei expected
        assertLt(received, 0.001 ether, "Bounce-back should receive almost nothing due to trap fee");
    }

    function test_normal_direction_during_trap_has_normal_fee() public {
        _depositAndFill();

        assertTrue(hook.trapTriggered(poolKey.toId()));

        // depositWasToken0 = true, fill direction was oneForZero (price up)
        // Normal direction (same as fill) = oneForZero = !zeroForOne
        uint24 normalDirFee = hook.getSwapFee(poolKey.toId(), false); // oneForZero
        uint24 bounceDirFee = hook.getSwapFee(poolKey.toId(), true);  // zeroForOne (bounce)

        assertEq(normalDirFee, 3000, "Normal direction should have normal fee");
        assertEq(bounceDirFee, 999999, "Bounce direction should have trap fee");
    }

    function test_trap_isolated_between_pools() public {
        _depositAndFill(); // fills pool 1

        assertTrue(hook.trapTriggered(poolKey.toId()), "Pool 1 trap should be active");
        assertFalse(hook.trapTriggered(poolKey2.toId()), "Pool 2 trap should not be active");
    }

    function test_setNormalFee() public {
        vm.prank(owner);
        hook.setNormalFee(500);
        assertEq(hook.normalFee(), 500);
    }

    // ========== Partial Fill Tests ==========

    function test_deposit_fillPercent_zero_reverts() public {
        vm.prank(owner);
        vm.expectRevert(LimitOrderHook.InvalidFillPercent.selector);
        hook.deposit(poolKey, 60, 120, 1 ether, 0);
    }

    function test_deposit_fillPercent_over100_reverts() public {
        vm.prank(owner);
        vm.expectRevert(LimitOrderHook.InvalidFillPercent.selector);
        hook.deposit(poolKey, 60, 120, 1 ether, 101);
    }

    function test_partial_fill_stores_fillPercent() public {
        vm.prank(owner);
        hook.deposit(poolKey, 60, 120, 1 ether, 75);

        (,,,, uint8 fillPct) = hook.orders(poolKey.toId());
        assertEq(fillPct, 75);
    }

    function test_partial_fill_50_percent() public {
        // Deposit with 50% fill threshold
        // Range [60, 120], depositIsToken0=true
        // Threshold = 60 + (120-60)*50/100 = 90
        vm.prank(owner);
        hook.deposit(poolKey, 60, 120, 1 ether, 50);

        assertTrue(hook.hasOrder(poolKey.toId()));

        PoolSwapTest.TestSettings memory settings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});

        // Swap to push price past tick 90 (partial threshold)
        vm.prank(swapper);
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: false,
                amountSpecified: -10 ether,
                sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
            }),
            settings,
            ""
        );

        (, int24 tickAfter,,) = IPoolManager(manager).getSlot0(poolKey.toId());

        if (tickAfter >= 90) {
            // Order should have been filled at the partial threshold
            assertFalse(hook.hasOrder(poolKey.toId()), "Order should be filled at 50% threshold");
            assertTrue(hook.trapTriggered(poolKey.toId()), "Trap should activate on partial fill");

            // Claim and verify we got tokens
            vm.prank(owner);
            hook.claim(poolKey);
            assertFalse(hook.trapTriggered(poolKey.toId()), "Trap should reset after claim");
        }
    }

    function test_full_fill_100_unchanged() public {
        // With fillPercent=100, behavior identical to original
        vm.prank(owner);
        hook.deposit(poolKey, 60, 120, 1 ether, 100);

        PoolSwapTest.TestSettings memory settings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});

        vm.prank(swapper);
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: false,
                amountSpecified: -10 ether,
                sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
            }),
            settings,
            ""
        );

        (, int24 tickAfter,,) = IPoolManager(manager).getSlot0(poolKey.toId());

        if (tickAfter >= 120) {
            assertFalse(hook.hasOrder(poolKey.toId()), "Full fill should clear order");
            assertTrue(hook.trapTriggered(poolKey.toId()), "Trap should activate");
        }
    }

    // ========== Security Fix Tests ==========

    function test_setOwner_zero_address_reverts() public {
        vm.prank(owner);
        vm.expectRevert(LimitOrderHook.ZeroAddress.selector);
        hook.setOwner(address(0));
    }

    function test_claim_per_pool_isolation() public {
        // Pool 1 = token0/token1, Pool 2 = token0/token2 (share token0)
        vm.prank(owner);
        hook.deposit(poolKey, 60, 120, 1 ether, 100);
        vm.prank(owner);
        hook.deposit(poolKey2, 60, 120, 1 ether, 100);

        PoolSwapTest.TestSettings memory settings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});

        // Fill pool 1
        vm.prank(swapper);
        swapRouter.swap(
            poolKey,
            SwapParams({
                zeroForOne: false,
                amountSpecified: -10 ether,
                sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
            }),
            settings,
            ""
        );

        // Fill pool 2
        vm.prank(swapper);
        swapRouter.swap(
            poolKey2,
            SwapParams({
                zeroForOne: false,
                amountSpecified: -10 ether,
                sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
            }),
            settings,
            ""
        );

        // Both should be filled
        assertFalse(hook.hasOrder(poolKey.toId()), "Pool 1 should be filled");
        assertFalse(hook.hasOrder(poolKey2.toId()), "Pool 2 should be filled");

        // Claim pool 1 — should NOT drain pool 2's shared token0
        vm.prank(owner);
        hook.claim(poolKey);

        // Pool 2 should still have claimable tokens
        uint256 c0 = hook.claimable0(poolKey2.toId());
        uint256 c1 = hook.claimable1(poolKey2.toId());
        assertTrue(c0 > 0 || c1 > 0, "Pool 2 should still have claimable tokens after pool 1 claim");

        // Claim pool 2 — should still get its own tokens
        uint256 ownerToken2Before = token2.balanceOf(owner);

        vm.prank(owner);
        hook.claim(poolKey2);

        uint256 ownerToken2After = token2.balanceOf(owner);
        assertTrue(
            ownerToken2After > ownerToken2Before,
            "Pool 2 claim should transfer token2"
        );

        // Both pools fully claimed
        assertEq(hook.claimable0(poolKey.toId()), 0, "Pool 1 claimable0 should be 0");
        assertEq(hook.claimable1(poolKey.toId()), 0, "Pool 1 claimable1 should be 0");
        assertEq(hook.claimable0(poolKey2.toId()), 0, "Pool 2 claimable0 should be 0");
        assertEq(hook.claimable1(poolKey2.toId()), 0, "Pool 2 claimable1 should be 0");
    }
}
