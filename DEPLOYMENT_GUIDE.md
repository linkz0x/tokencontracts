# Deployment Guide — LotteryHook v6

This guide walks you through deploying the GameToken + LotteryHook system on **Base** or **Ethereum mainnet** using Remix IDE + MetaMask. All compilation and deployment are in-browser — no local Solidity tooling required.

## What changed in v6

| Change | Why |
|---|---|
| Hook permissions: `0x2044` → `0x20CC` | Fee bug fix: hook now uses both `beforeSwap` + `afterSwap` to cover all four (buy/sell)×(exactIn/exactOut) cases. Previously fees were silently skipped on buy+exactIn (the default Uniswap UI path). |
| Hook falls through to jackpot on dividend failure | Prevents first-swap deadlock when `effectiveSupply == 0`. Any revert in `distributeDividends` now routes that portion to the jackpot. |
| Deployer must reserve 0.1% of supply | Keeps `effectiveSupply > 0` from launch. Combined with the hook-side fallback, this is defense-in-depth. |
| Deployer contract `LOTTERY_HOOK_FLAGS` updated | Must re-mine a salt — any v5 salt will not match. |

**Important:** v5 deployments cannot upgrade in place. v6 is a fresh deployment.

---

## Chain addresses (verified from Uniswap's official deployments repo)

### Base (chainId 8453)

| Contract | Address |
|---|---|
| PoolManager | `0x498581ff718922c3f8e6a244956af099b2652b2b` |
| PositionManager | `0x7c5f5a4bbd8fd63184577525326123b519429bdc` |
| Universal Router (v2.1) | `0xf3a4f4094bd2c6c06ca2f61789d8727b8d1e7259` |
| V4 Quoter | `0x0d5e0f971ed27fbff6c2837bf31316121532048d` |

### Ethereum Mainnet (chainId 1)

| Contract | Address |
|---|---|
| PoolManager | `0x000000000004444c5dc75cB358380D2e3dE08A90` |
| PositionManager | `0xbd216513d74c8cf14cf4747e6aaa6420ff64ee9e` |
| Universal Router | `0xd92a36b0000531ef3063ded4de20a0783308446c` |
| V4 Quoter | `0x52f0e24d1c21c8a0cb1e5a5dd6198556bd9e1203` |

Source: https://github.com/Uniswap/contracts/tree/main/deployments

---

## Deployment steps

### 0. Prep

- Open https://remix.ethereum.org
- Create three files in the Remix file explorer:
  - `GameToken.sol` (paste contents of `outputs/GameToken_v6.sol`)
  - `LotteryHook.sol` (paste contents of `outputs/LotteryHook_v6.sol`)
  - `LotteryHookDeployer.sol` (paste contents of `outputs/LotteryHookDeployer_v6.sol`)
- In Remix's Solidity Compiler tab:
  - Compiler: `0.8.26`
  - Enable optimization: 200 runs
  - EVM version: `cancun`
- Connect MetaMask to Base (or Ethereum mainnet) via the "Injected Provider" environment in Remix.

### 1. Deploy GameToken

Deploy `GameToken` with constructor args:
- `name_`: e.g. `"Lotto Token"`
- `symbol_`: e.g. `"LOTTO"`

After deploy, the deployer wallet holds **all 1,000,000,000 tokens**.

**Save the GameToken address.**

### 2. Deploy LotteryHookDeployer

Deploy `LotteryHookDeployer` — no constructor args.

**Save the LotteryHookDeployer address.**

### 3. Get the LotteryHook bytecode

Compile `LotteryHook.sol` (do NOT deploy directly). In Remix:

- Solidity Compiler tab → Compilation Details → Click "BYTECODE" → copy the `object` field.

This is the creation bytecode you'll pass to `mineSalt` and `deployHook` in the next step.

### 4. Mine a salt for the hook address

In Remix, expand the deployed `LotteryHookDeployer` contract. Call `mineSalt` as a **view function** (no gas cost) with:

| Param | Value |
|---|---|
| `poolManager` | PoolManager address for your chain (see table above) |
| `gameToken` | GameToken address from step 1 |
| `feeRecipient` | Your wallet address |
| `owner` | Your wallet address |
| `creationCode` | The bytecode string from step 3 (prefix with `0x` if Remix strips it) |
| `startIdx` | `0` on first try |
| `iterations` | `200000` |

It returns `(foundSalt, predictedAddress)`. If `foundSalt == 0x0`, the address wasn't found in that range — retry with `startIdx = 200000`, `400000`, etc., incrementing by the iterations. Typically a valid salt is found within the first few hundred thousand iterations for the `0x20CC` flag pattern.

**Save the foundSalt and predictedAddress.**

Verify: the last 14 bits of `predictedAddress` (i.e. the last ~3 hex chars) must satisfy `predictedAddress & 0x3FFF == 0x20CC`. In practice, the last 4 hex digits of the address will end in `20CC`, or e.g. `a0CC`, `60CC`, etc. — the mask only checks the low 14 bits.

### 5. Deploy the hook

Call `deployHook` on the LotteryHookDeployer with the SAME params as `mineSalt`, replacing `startIdx`/`iterations` with the `foundSalt` from step 4. This is a non-view transaction — costs real gas.

After confirmation, the hook is deployed at `predictedAddress`.

**Save the hook address (= predictedAddress).**

### 6. Wire the hook into the token (one-time, irreversible)

On the deployed GameToken, call:

```
setLotteryHook(hookAddress)
```

This can only be called once. After this, the hook is the sole authorized caller of `distributeDividends`.

### 7. Exclude the PoolManager from dividends

On the GameToken, call:

```
setExcludedFromDividends(poolManagerAddress, true)
```

This prevents the pool's token balance (which is huge after LP) from counting as eligible for dividends. If you skip this, ~100% of dividend ETH would be routed to the pool itself, never claimable by anyone.

### 8. Reserve 0.1% of supply before adding LP

Before step 9, transfer 99.9% of your tokens to yourself from yourself is a no-op — instead: **do NOT add all 1B tokens as LP. Keep 1,000,000 tokens (0.1%) in your deployer wallet.**

This keeps `effectiveSupply > 0` at launch. Without this, the hook's try/catch fallback would route ALL dividends to the jackpot until a real buyer shows up. With it, dividends flow to YOU (the deployer reserve) starting from the first swap, and to buyers as they accumulate.

- LP amount: `999,000,000 * 1e18` tokens
- Reserve: `1,000,000 * 1e18` tokens in the deployer wallet

### 9. Add ETH + token liquidity to the pool

Via the Uniswap app (https://app.uniswap.org) or PositionManager directly:

1. Create a v4 pool with:
   - currency0: `ETH` (address `0x000...000`) — address(0) is always currency0 by sort order
   - currency1: Your GameToken address
   - Fee tier: `3000` (0.3%)
   - Tick spacing: `60` (default for 0.3% tier)
   - Hook: Your hook address from step 5
2. Initialize with your chosen starting price.
3. Add the initial LP:
   - 1 ETH (or your chosen amount)
   - 999,000,000 tokens
   - Full range (or your chosen tick range)

**Approve your GameToken to the PositionManager / Permit2 first.**

### 10. Done — the pool is live

The 10-minute launch phase begins when the pool is initialized (timestamp captured in `beforeInitialize`).

Launch-phase taxes:
- Minutes 0–2: 30% total (28.3% jackpot / 0.7% protocol / 1.0% dividends)
- Minutes 2–5: 20% total
- Minutes 5–10: 10% total
- After 10 minutes: 4.7% + 0.3% LP = 5% on both buys and sells

Game starts (first round timer begins at 30 minutes) on the first swap after the 10-minute launch phase ends.

---

## Post-launch verification

Within the first 15 minutes of launch, do a small test buy (e.g. 0.01 ETH) via the Uniswap frontend. Then check the hook contract on Basescan/Etherscan for these events:

| Event | What to check |
|---|---|
| `FeesCollected` | Fires on every swap. `protocolPortion`, `jackpotPortion`, `dividendPortion` all > 0 after launch phase. |
| `BuyQualified` | Fires if buy ≥ 0.008 ETH (after launch). Sets `lastBuyer = tx.origin`. |
| `DividendsRedirectedToJackpot` | Should fire for the first swap if you didn't keep a reserve. If you DID keep a reserve, this should NOT fire. |

Critical verifications:
- `FeesCollected` fires on **buy+exactIn** (the default Uniswap UI path). This is the bug v6 fixes — if you don't see this event on a normal Uniswap frontend buy, something is wrong with the deployment.
- `accumulatedProtocolFees()` should grow on every swap.
- `jackpot()` should grow on every swap.

If dividends are working correctly, call `effectiveSupply()` on the token and you should see your 1M token reserve (or larger if buyers have accumulated). Call `withdrawableDividendOf(yourWallet)` to see your claimable ETH.

---

## If something goes wrong

| Symptom | Likely cause | Fix |
|---|---|---|
| Pool initialize reverts with `PoolMustBeEthPaired` | You paired the token against a non-ETH currency. | Pair against native ETH (`address(0)`) as currency0. |
| Hook address doesn't match flags | You computed `mineSalt` with wrong params, or you used v5 bytecode | Re-run `mineSalt` with the v6 bytecode and exact params. |
| Swap reverts with `HookDeltaExceedsSwapAmount` | Theoretical — would require a fee > 100%, which our caps prevent | Shouldn't happen; file an issue. |
| First swap reverts even with reserve | `setExcludedFromDividends` wasn't called for PoolManager | Call it before first swap. The token contract allows this post-deploy via `onlyOwner`. |
| `distributeDividends` reverts with `OnlyHook` | You called it directly, or `setLotteryHook` wasn't called | Only the hook can call this. If `setLotteryHook` wasn't called, the hook's try/catch will redirect dividends to jackpot — it'll still work but dividends won't flow until you wire up the hook. |

---

## Security notes

- The hook is non-upgradeable — deploy once, live forever. The deployer can change `minQualifyingBuy` and `feeRecipient` but cannot modify fee math, flag bits, or the lottery mechanics.
- `setLotteryHook` is one-time on the token. After the first call, the hook address is immutable.
- `tx.origin` is used to identify the last buyer for the lottery. This is game state, not authorization — a well-audited tradeoff for router-wrapped swaps. Relay-based attacks are possible but economically irrational (attacker would pay the full buy cost to seize lastBuyer status for someone else).
- `beforeSwapReturnDelta` is enabled. This is the "NoOp rug pull" flag per the uniswap-hooks security skill. Our usage is fee-skimming only, never a full-swap takeover; the hook can never return a specifiedDelta ≥ |amountSpecified| because `feeBps` is capped at 3000 (30%).