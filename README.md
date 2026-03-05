# LimitOrderHook

Uniswap V4 hook that implements on-chain limit orders. One hook deployment supports multiple token pairs — each pool can have one active limit order managed by the hook owner.

## How it works

1. **Deposit** — owner provides single-sided liquidity into a narrow tick range above or below the current price
2. **Fill** — when a swap moves the price through the order's tick range, the `afterSwap` hook automatically removes the liquidity and mints ERC-6909 claim tokens
3. **Claim** — owner converts ERC-6909 claims into real ERC-20 tokens

The hook enforces that only the owner can add/remove liquidity (via `beforeAddLiquidity` / `beforeRemoveLiquidity` guards), making the position function as a limit order rather than open LP.

## Architecture

```
LimitOrderHook (single deployment)
├── Pool A (WETH/USDC) → Order { tickLower, tickUpper, exists, depositIsToken0 }
├── Pool B (WETH/DAI)  → Order { ... }
└── Pool C (...)        → Order { ... }
```

- `mapping(PoolId => Order)` — one order per pool
- Pools tracked via `_poolIds[]` array + `_poolTracked` dedup mapping
- Constant `POSITION_SALT = bytes32(1)` for all positions

## Hook flags

```
AFTER_INITIALIZE | BEFORE_ADD_LIQUIDITY | BEFORE_REMOVE_LIQUIDITY | AFTER_SWAP
```

Hook address must encode these flags in its lowest 14 bits. Deployment scripts mine a CREATE2 salt to achieve this.

## Contract API

### Owner functions

| Function | Description |
|----------|-------------|
| `initializePool(PoolKey, sqrtPriceX96)` | Create a new pool with this hook |
| `deposit(PoolKey, tickLower, tickUpper, liquidityAmount)` | Place a limit order |
| `withdraw(PoolKey)` | Cancel an active order, get tokens back |
| `claim(PoolKey)` | Convert ERC-6909 claims to ERC-20 after fill |
| `setOwner(address)` | Transfer ownership |

### View functions

| Function | Returns |
|----------|---------|
| `orders(PoolId)` | `(tickLower, tickUpper, exists, depositIsToken0)` |
| `hasOrder(PoolId)` | `bool` |
| `getPoolCount()` | `uint256` |
| `getPoolId(uint256 index)` | `PoolId` |
| `owner()` | `address` |
| `poolManager()` | `address` |

### Events

- `Deposited(poolId, token, amount, tickLower, tickUpper)`
- `Withdrawn(poolId)`
- `OrderFilled(poolId, amountReceived, tokenReceived)`
- `PoolInitialized(poolId)`
- `OwnerUpdated(oldOwner, newOwner)`

## Order fill mechanics

In `afterSwap`, the hook checks whether the price has crossed the order's tick range:

- **Deposited token0** (price was below range) → filled when `currentTick >= tickUpper`
- **Deposited token1** (price was above range) → filled when `currentTick < tickLower`

On fill: liquidity is removed, debts are settled, and proceeds are minted as ERC-6909 claims. The hook can't call `take()` during a swap callback (PoolManager may not have physical tokens yet), so ERC-6909 mint is used instead. Owner later calls `claim()` to burn claims and receive real tokens.

## Deployments

| Network | Hook Address |
|---------|-------------|
| Base Mainnet | `0x426683Cd3829496bFD228c2746b99390bB89Da40` |
| Base Sepolia | `0x05e747412f2B8ce70B4Fd06EcEb2CdA236dE1a40` |

## Project structure

```
src/
  LimitOrderHook.sol        — main contract

script/
  Deploy.s.sol              — testnet deploy (creates mock tokens + hook + pool)
  DeployMainnet.s.sol       — mainnet deploy (hook + pool, tokens must exist)
  Deposit.s.sol             — place a limit order via CLI
  Claim.s.sol               — claim filled order tokens via CLI
  TestSwap.s.sol            — trigger a swap to test order fill

test/
  LimitOrderHook.t.sol      — 15 tests covering multi-pool orders, fills, edge cases

frontend/
  index.html                — single-file UI (ethers.js from CDN, no build step)
```

## Usage

### Build & test

```bash
forge build
forge test -vvv
```

### Deploy (testnet)

```bash
# Set .env: PRIVATE_KEY
source .env
forge script script/Deploy.s.sol --rpc-url https://sepolia.base.org --broadcast
```

### Deploy (mainnet)

```bash
# Set .env: PRIVATE_KEY, POOL_MANAGER, TOKEN0, TOKEN1, FEE, TICK_SPACING, SQRT_PRICE, RPC
source .env
forge script script/DeployMainnet.s.sol --rpc-url $RPC --broadcast
```

### Place order via CLI

```bash
# Set .env: HOOK_ADDRESS, TOKEN0, TOKEN1
forge script script/Deposit.s.sol --rpc-url $RPC --broadcast
```

### Claim after fill

```bash
forge script script/Claim.s.sol --rpc-url $RPC --broadcast
```

### Frontend

Open `frontend/index.html` in a browser. Connect wallet (MetaMask/Rabby). The UI supports:

- Initializing new pools
- Placing limit orders with human-readable price inputs (auto-converts to ticks)
- Auto-fetching token decimals and symbols from contracts
- Cancelling orders
- Claiming filled orders
- Viewing order status and balances

## Dependencies

- [Uniswap v4-core](https://github.com/Uniswap/v4-core)
- [OpenZeppelin Contracts](https://github.com/OpenZeppelin/openzeppelin-contracts)
- [Solmate](https://github.com/transmissions11/solmate) (test mocks only)
- Solidity 0.8.26, EVM target: Cancun
