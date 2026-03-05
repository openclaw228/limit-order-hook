// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {LPFeeLibrary} from "v4-core/src/libraries/LPFeeLibrary.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title LimitOrderHook (Trap Variant)
/// @notice Uniswap V4 hook with dynamic fee "trap" for limit orders.
/// Normal fee on swaps. After order fill, 99.9999% fee on bounce-back direction.
/// Pool is open to external LPs for aggregator visibility.
contract LimitOrderHook is IHooks {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;
    using BalanceDeltaLibrary for BalanceDelta;
    using SafeERC20 for IERC20;

    error NotOwner();
    error NotPoolManager();
    error HookNotImplemented();
    error NoPosition();
    error PositionExists();
    error TrapActive();
    error InvalidFillPercent();
    error ZeroAddress();

    struct Order {
        int24 tickLower;
        int24 tickUpper;
        bool exists;
        bool depositIsToken0;
        uint8 fillPercent; // 1-100, threshold for fill trigger
    }

    IPoolManager public immutable poolManager;
    address public owner;
    bytes32 public constant POSITION_SALT = bytes32(uint256(1));

    /// @notice Limit order per pool
    mapping(PoolId => Order) public orders;

    /// @notice True when order filled — reverse direction gets punitive fee
    mapping(PoolId => bool) public trapTriggered;

    /// @notice Deposit direction at fill time (needed for trap fee logic)
    mapping(PoolId => bool) public filledDepositWasToken0;

    /// @notice Per-pool claimable amounts (ERC-6909 minted on fill)
    mapping(PoolId => uint256) public claimable0;
    mapping(PoolId => uint256) public claimable1;

    /// @notice Normal swap fee in hundredths of a bip (3000 = 0.3%)
    uint24 public normalFee = 3000;

    /// @notice Punitive fee when trap is active (99.9999%)
    uint24 public constant TRAP_FEE = 999999;

    /// @notice All pools initialized with this hook
    PoolId[] private _poolIds;
    mapping(PoolId => bool) private _poolTracked;

    event Deposited(PoolId indexed poolId, address indexed token, uint256 amount, int24 tickLower, int24 tickUpper, uint8 fillPercent);
    event Withdrawn(PoolId indexed poolId);
    event OrderFilled(PoolId indexed poolId, uint256 amountReceived, address indexed tokenReceived);
    event TrapActivated(PoolId indexed poolId);
    event TrapDeactivated(PoolId indexed poolId);
    event PoolInitialized(PoolId indexed poolId);
    event OwnerUpdated(address indexed oldOwner, address indexed newOwner);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    constructor(IPoolManager _poolManager, address _owner) {
        poolManager = _poolManager;
        owner = _owner;
    }

    function setOwner(address _newOwner) external onlyOwner {
        if (_newOwner == address(0)) revert ZeroAddress();
        emit OwnerUpdated(owner, _newOwner);
        owner = _newOwner;
    }

    function setNormalFee(uint24 _fee) external onlyOwner {
        normalFee = _fee;
    }

    // ========== POOL MANAGEMENT ==========

    /// @notice Initialize a new pool with this hook attached
    function initializePool(PoolKey calldata key, uint160 sqrtPriceX96) external onlyOwner returns (int24 tick) {
        tick = poolManager.initialize(key, sqrtPriceX96);
        // Track pool here in case afterInitialize doesn't fire (reentrancy)
        _trackPool(key.toId());
    }

    /// @notice Get number of pools initialized with this hook
    function getPoolCount() external view returns (uint256) {
        return _poolIds.length;
    }

    /// @notice Get pool ID by index
    function getPoolId(uint256 index) external view returns (PoolId) {
        return _poolIds[index];
    }

    /// @notice Check if an order exists for a pool
    function hasOrder(PoolId poolId) external view returns (bool) {
        return orders[poolId].exists;
    }

    /// @notice Get the fee that would be charged for a swap direction
    function getSwapFee(PoolId poolId, bool zeroForOne) external view returns (uint24) {
        if (trapTriggered[poolId]) {
            bool wasToken0 = filledDepositWasToken0[poolId];
            bool isBounceBack = wasToken0 ? zeroForOne : !zeroForOne;
            if (isBounceBack) return TRAP_FEE;
        }
        return normalFee;
    }

    // ========== DEPOSIT / WITHDRAW / CLAIM ==========

    /// @notice Owner deposits tokens and creates LP position in a pool
    function deposit(
        PoolKey calldata key,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidityAmount,
        uint8 fillPercent
    ) external onlyOwner {
        PoolId poolId = key.toId();
        if (orders[poolId].exists) revert PositionExists();
        if (trapTriggered[poolId]) revert TrapActive();
        if (fillPercent == 0 || fillPercent > 100) revert InvalidFillPercent();

        (, int24 currentTick,,) = poolManager.getSlot0(poolId);

        orders[poolId] = Order({
            tickLower: tickLower,
            tickUpper: tickUpper,
            exists: true,
            depositIsToken0: currentTick < tickLower,
            fillPercent: fillPercent
        });

        bytes memory callbackData = abi.encode(
            CallbackAction.ADD_LIQUIDITY,
            abi.encode(key, tickLower, tickUpper, liquidityAmount)
        );
        poolManager.unlock(callbackData);

        emit Deposited(
            poolId,
            orders[poolId].depositIsToken0
                ? Currency.unwrap(key.currency0)
                : Currency.unwrap(key.currency1),
            liquidityAmount,
            tickLower,
            tickUpper,
            fillPercent
        );
    }

    /// @notice Owner withdraws all remaining liquidity from a pool
    function withdraw(PoolKey calldata key) external onlyOwner {
        PoolId poolId = key.toId();
        Order storage order = orders[poolId];
        if (!order.exists) revert NoPosition();

        (uint128 liquidity,,) = poolManager.getPositionInfo(
            poolId,
            address(this),
            order.tickLower,
            order.tickUpper,
            POSITION_SALT
        );

        if (liquidity == 0) {
            order.exists = false;
            return;
        }

        bytes memory callbackData = abi.encode(
            CallbackAction.REMOVE_LIQUIDITY,
            abi.encode(key, order.tickLower, order.tickUpper, liquidity, owner)
        );
        poolManager.unlock(callbackData);

        order.exists = false;
        emit Withdrawn(poolId);
    }

    /// @notice Owner claims ERC-6909 tokens accumulated from filled orders
    function claim(PoolKey calldata key) external onlyOwner {
        PoolId poolId = key.toId();
        bytes memory callbackData = abi.encode(
            CallbackAction.CLAIM_TOKENS,
            abi.encode(key, poolId)
        );
        poolManager.unlock(callbackData);

        if (trapTriggered[poolId]) {
            trapTriggered[poolId] = false;
            emit TrapDeactivated(poolId);
        }
    }

    // ========== UNLOCK CALLBACK ==========

    enum CallbackAction { ADD_LIQUIDITY, REMOVE_LIQUIDITY, CLAIM_TOKENS }

    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        (CallbackAction action, bytes memory innerData) = abi.decode(data, (CallbackAction, bytes));

        if (action == CallbackAction.ADD_LIQUIDITY) {
            (PoolKey memory key, int24 tickLower, int24 tickUpper, uint128 liquidityAmount) =
                abi.decode(innerData, (PoolKey, int24, int24, uint128));

            (BalanceDelta delta,) = poolManager.modifyLiquidity(
                key,
                ModifyLiquidityParams({
                    tickLower: tickLower,
                    tickUpper: tickUpper,
                    liquidityDelta: int256(uint256(liquidityAmount)),
                    salt: POSITION_SALT
                }),
                ""
            );

            _settleIfNeeded(key.currency0, delta.amount0(), owner);
            _settleIfNeeded(key.currency1, delta.amount1(), owner);
            _takeIfNeeded(key.currency0, delta.amount0(), owner);
            _takeIfNeeded(key.currency1, delta.amount1(), owner);
        } else if (action == CallbackAction.REMOVE_LIQUIDITY) {
            (PoolKey memory key, int24 tickLower, int24 tickUpper, uint128 liquidity, address recipient) =
                abi.decode(innerData, (PoolKey, int24, int24, uint128, address));

            (BalanceDelta delta,) = poolManager.modifyLiquidity(
                key,
                ModifyLiquidityParams({
                    tickLower: tickLower,
                    tickUpper: tickUpper,
                    liquidityDelta: -int256(uint256(liquidity)),
                    salt: POSITION_SALT
                }),
                ""
            );

            _takeIfNeeded(key.currency0, delta.amount0(), recipient);
            _takeIfNeeded(key.currency1, delta.amount1(), recipient);
            _settleIfNeeded(key.currency0, delta.amount0(), recipient);
            _settleIfNeeded(key.currency1, delta.amount1(), recipient);
        } else if (action == CallbackAction.CLAIM_TOKENS) {
            (PoolKey memory key, PoolId poolId) = abi.decode(innerData, (PoolKey, PoolId));

            uint256 amount0 = claimable0[poolId];
            uint256 amount1 = claimable1[poolId];

            if (amount0 > 0) {
                claimable0[poolId] = 0;
                poolManager.burn(address(this), key.currency0.toId(), amount0);
                poolManager.take(key.currency0, owner, amount0);
            }
            if (amount1 > 0) {
                claimable1[poolId] = 0;
                poolManager.burn(address(this), key.currency1.toId(), amount1);
                poolManager.take(key.currency1, owner, amount1);
            }
        }

        return "";
    }

    // ========== HOOK CALLBACKS ==========

    function afterSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata,
        BalanceDelta,
        bytes calldata
    ) external override onlyPoolManager returns (bytes4, int128) {
        if (sender == address(this)) return (IHooks.afterSwap.selector, 0);

        PoolId poolId = key.toId();
        Order storage order = orders[poolId];
        if (!order.exists) return (IHooks.afterSwap.selector, 0);

        (uint128 liquidity,,) = poolManager.getPositionInfo(
            poolId,
            address(this),
            order.tickLower,
            order.tickUpper,
            POSITION_SALT
        );

        if (liquidity == 0) return (IHooks.afterSwap.selector, 0);

        (, int24 currentTick,,) = poolManager.getSlot0(poolId);

        bool shouldWithdraw;
        if (order.fillPercent == 100) {
            // Full fill: original behavior
            shouldWithdraw = order.depositIsToken0
                ? currentTick >= order.tickUpper
                : currentTick < order.tickLower;
        } else {
            // Partial fill: compute threshold tick
            int24 range = order.tickUpper - order.tickLower;
            int24 offset = int24(int256(range) * int256(uint256(order.fillPercent)) / 100);
            if (order.depositIsToken0) {
                shouldWithdraw = currentTick >= order.tickLower + offset;
            } else {
                shouldWithdraw = currentTick < order.tickUpper - offset;
            }
        }

        if (!shouldWithdraw) return (IHooks.afterSwap.selector, 0);

        // Remove all liquidity — order is filled
        (BalanceDelta delta,) = poolManager.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: order.tickLower,
                tickUpper: order.tickUpper,
                liquidityDelta: -int256(uint256(liquidity)),
                salt: POSITION_SALT
            }),
            ""
        );

        // Settle debts, mint ERC-6909 claims for profits
        // (can't use take() here — PoolManager may not have physical tokens yet)
        _settleIfNeeded(key.currency0, delta.amount0(), owner);
        _settleIfNeeded(key.currency1, delta.amount1(), owner);
        _mintIfNeeded(key.currency0, delta.amount0());
        _mintIfNeeded(key.currency1, delta.amount1());

        // Track per-pool claimable amounts
        if (delta.amount0() > 0) claimable0[poolId] += uint256(uint128(delta.amount0()));
        if (delta.amount1() > 0) claimable1[poolId] += uint256(uint128(delta.amount1()));

        order.exists = false;
        trapTriggered[poolId] = true;
        filledDepositWasToken0[poolId] = order.depositIsToken0;
        emit TrapActivated(poolId);

        if (order.depositIsToken0) {
            emit OrderFilled(
                poolId,
                delta.amount1() > 0 ? uint256(uint128(delta.amount1())) : 0,
                Currency.unwrap(key.currency1)
            );
        } else {
            emit OrderFilled(
                poolId,
                delta.amount0() > 0 ? uint256(uint128(delta.amount0())) : 0,
                Currency.unwrap(key.currency0)
            );
        }

        return (IHooks.afterSwap.selector, 0);
    }

    function afterInitialize(
        address,
        PoolKey calldata key,
        uint160,
        int24
    ) external override onlyPoolManager returns (bytes4) {
        _trackPool(key.toId());
        return IHooks.afterInitialize.selector;
    }

    function beforeAddLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        bytes calldata
    ) external override onlyPoolManager returns (bytes4) {
        return IHooks.beforeAddLiquidity.selector;
    }

    function beforeRemoveLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        bytes calldata
    ) external override onlyPoolManager returns (bytes4) {
        return IHooks.beforeRemoveLiquidity.selector;
    }

    // ========== INTERNAL HELPERS ==========

    function _trackPool(PoolId poolId) internal {
        if (!_poolTracked[poolId]) {
            _poolTracked[poolId] = true;
            _poolIds.push(poolId);
            emit PoolInitialized(poolId);
        }
    }

    function _settleIfNeeded(Currency currency, int128 delta, address payer) internal {
        if (delta >= 0) return;
        uint256 amount = uint256(uint128(-delta));
        poolManager.sync(currency);
        IERC20(Currency.unwrap(currency)).safeTransferFrom(payer, address(poolManager), amount);
        poolManager.settle();
    }

    function _takeIfNeeded(Currency currency, int128 delta, address recipient) internal {
        if (delta <= 0) return;
        poolManager.take(currency, recipient, uint256(uint128(delta)));
    }

    function _mintIfNeeded(Currency currency, int128 delta) internal {
        if (delta <= 0) return;
        poolManager.mint(address(this), currency.toId(), uint256(uint128(delta)));
    }

    // ========== NOT IMPLEMENTED ==========

    function beforeInitialize(address, PoolKey calldata, uint160)
        external pure override returns (bytes4)
    {
        revert HookNotImplemented();
    }

    function afterAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, BalanceDelta, BalanceDelta, bytes calldata)
        external pure override returns (bytes4, BalanceDelta)
    {
        revert HookNotImplemented();
    }

    function afterRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, BalanceDelta, BalanceDelta, bytes calldata)
        external pure override returns (bytes4, BalanceDelta)
    {
        revert HookNotImplemented();
    }

    function beforeSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        bytes calldata
    ) external view override onlyPoolManager returns (bytes4, BeforeSwapDelta, uint24) {
        if (sender == address(this)) {
            return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }

        PoolId poolId = key.toId();

        if (trapTriggered[poolId]) {
            bool wasToken0 = filledDepositWasToken0[poolId];
            // depositIsToken0 → price went UP to fill → bounce-back = zeroForOne
            bool isBounceBack = wasToken0 ? params.zeroForOne : !params.zeroForOne;
            if (isBounceBack) {
                return (
                    IHooks.beforeSwap.selector,
                    BeforeSwapDeltaLibrary.ZERO_DELTA,
                    TRAP_FEE | LPFeeLibrary.OVERRIDE_FEE_FLAG
                );
            }
        }

        return (
            IHooks.beforeSwap.selector,
            BeforeSwapDeltaLibrary.ZERO_DELTA,
            normalFee | LPFeeLibrary.OVERRIDE_FEE_FLAG
        );
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external pure override returns (bytes4)
    {
        revert HookNotImplemented();
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external pure override returns (bytes4)
    {
        revert HookNotImplemented();
    }
}
