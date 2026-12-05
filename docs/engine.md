# Engine configuration and integration

The engine is a Node.js ES-module application, with vendored ethers 6.13.5. `node --test engine/test/*.test.mjs` is entirely offline. `Engine` is exported from `engine/engine.mjs`; dependencies (RPC reader, pool reader, signer, relay and journal) are injected, and tests replace them with deterministic local fixtures.

## Configuration

All raw amounts, chain IDs, gas prices and token-denominated limits are **decimal strings**, converted to `BigInt`. Addresses are validated with EIP-55 checksums when mixed case, must not be zero, and are normalized. Token decimals are checked on chain; they describe human formatting only. The `tokens` registry must include the loan asset, wrapped native asset and all route tokens.

The required identity fields are `chainId`, `readRpc`, `executor`, `user`, `sender`, `loanToken`, `wrappedNative` and `stateDirectory`. `executor` is the application contract; `sender` is the transaction-paying keeper wallet. `user` is the profit beneficiary whose on-chain rules authorize that sender. Separate directories and processes are required for separate users/senders. The CLI does not silently substitute the deployer or launch owner for these values.

| Rule field | Units / effect |
|---|---|
| `minAmount`, `maxAmount` | Raw loan units; bounded size search. Maximum is further limited by the user's contract rules. |
| `minNetProfit` | Raw loan units, **user's payout after the 10% operator share (of gross profit) and the reimbursement**. Stricter on-chain rule wins. |
| `maxCost` | Maximum gas/priority reimbursement in raw loan units, paid from the user's share. The engine holds the padded worst case (`gasLimit * maxFeePerGas`) to this cap, although it reimburses less. Stricter on-chain rule wins. |
| `maxGasPriceWei` | EIP-1559 fee ceiling. Candidate budget is `2 * observedBaseFee + priorityFeeWei`, and must fit both caps. |
| `priorityFeeWei` | Per-gas builder/validator tip, included once in the total gas cost. Must be positive for private relay inclusion. |
| `slippageBps` | Default 30 (0.3%), range 1–500. Each leg has its own positive minimum output. |
| `costSafetyBps` | Default 1000, range 0–5000. Added to non-native exact-output conversion costs. |
| `maxBuilderTipBps` | Default 2000, strictly below 9000. Rejects contested bidding. |
| `maxGas` | Default 1,500,000, absolute bound on estimated and simulated transaction gas. |
| `gasPaddingBps` | Default 2500. `ceil(estimate * 1.25)` is the gas limit used for final simulation, signing and the worst-case profit test. The reimbursement is `estimate * (ceil(baseFee * 9 / 8) + priorityFeeWei)`, without padding. |
| `samples`, `refinements` | Default 12 geometric/quadratic-spaced samples, then 10 bounded interval refinement steps. Reverting samples are excluded. |
| `maxRoutes` | Default 24. Bound on assembled routes per scan, not a liquidity guarantee. Registry ordering matters at the cap. |
| `pollMs` | Default 1000. Every newly observed head/hash invalidates the previous board, including reorgs. A disconnected reader cannot observe missed heads. |
| `confirmations` | Default 2. Trade status remains pending until the receipt is canonical at that depth. Reorgs deeper than this remain an operational risk. |

V2 pools contain `id`, `type: "v2"`, `address` (pair), `target` (router), sorted `token0`/`token1`, the actual `feeBps` and a `category`. The owner must verify a clone's fee formula. The engine checks that the router's factory resolves these tokens to this pair. Quotes use actual `getReserves()` and integer constant-product math.

V3 pools use `type: "v3"`, `address` (pool), `target` (**SwapRouter02**), `quoter` (**QuoterV2**), sorted token addresses, `fee` in millionths and `category`. Pool tokens, fee, router factory and pool address are cross-checked. QuoterV2 calls run through `eth_call` at the observed block. A legacy SwapRouter with a tuple deadline has a different ABI and is not interchangeable.

V4 pools use `type: "v4"`, `target` (PoolManager), `quoter` (V4Quoter), sorted token addresses, `key: { currency0, currency1, fee, tickSpacing, hooks }`, `hookData` (hex bytes) and `category`. The owner must verify that the quoter serves this manager and key. Both currencies must be ERC20 contracts. A protocol-defined zero `hooks` means a pool without hooks; it does not stand in for a missing external address. Every nonzero hook needs on-chain owner permission. Sender-dependent hooks may quote differently for the quoter and executor; exact executor simulation is decisive.

Categories are `long-tail`, `new-launch`, `new-venue`, `hook`, `liquidation-dislocation` and `blue-chip`. `blueChip` is explicit token metadata maintained by the operator. A plain cycle of only blue-chip tokens is rejected. Tags for new venues, launches or liquidation dislocations are trusted classification and should be supported by on-chain observations and owner review, not used to bypass the contest filter. No off-chain price API or oracle is consulted.

`costPath` is empty when borrowing wrapped native currency. Otherwise it is an ordered list of `{ "pool": <registered pool ID>, "tokenOut": <actual token address> }`, starting at the loan asset and ending at wrapped native currency. Quoting exact output backwards computes the loan-token amount needed to **buy** the ETH-equivalent gas budget, including conversion-pool fees and impact. This is more conservative than quoting an ETH sale. The engine does not execute this conversion; the sender manages its gas inventory. Use sufficiently liquid pools and review conversion manipulation risk.

## Execution lifecycle

1. Verify chain, executor code, token decimals and registered venue dependencies.
2. Read the user's current rules/nonce and all lender settings at the block. Missing/incompatible lenders are skipped. Read Morpho/Balancer token liquidity, Balancer's current fee collector and Aave's current premium. Both fees are rounded up when used as `maxLoanFee`, as the lenders round them.
3. Read reserve/price state and obtain exact-input quotes from on-chain pools/quoters. Generate cycles with two to four distinct pools and no repeated intermediate token. Bound size by configuration and the user's rules.
4. Rank sampled user profits, then try lender order Morpho → Balancer → Aave. Full execution simulation, not availability heuristics, proves each candidate can borrow and repay.
5. Estimate gas on full executor calldata, add padding, set the reimbursement to the estimate at the next block's highest possible price, test profit against the padded worst case, and simulate the exact final calldata. Reject insufficient user payout, oversized gas/cost budgets or excessive tips.
6. In live mode, verify the head and sender nonce/balance, sign an EIP-1559 transaction, inspect signed fields, recheck the head and simulate again. Persist the pending hash/nonce **before** submitting privately. There is no live `--once` mode.
7. Track canonical receipts. A timeout leaves submission uncertain and blocks the nonce. Expiry requires successful private cancellation before reusing a nonce; unknown external nonce consumption pauses further work for operator attention.

No direct coinbase transfers, gas tokens, token approvals from user wallets, public sends or public retry path exist. An RPC failure empties the opportunity board. Failed quotes reject their sample; failed final simulation rejects the candidate. The submitted contract's block/time deadlines remain an independent stale-execution guard.

## Status API and frontend handoff

`GET /status` returns status, chain, latest observed block/hash, current opportunities, a pending transaction and the last 100 log entries from this process. `GET /events` streams the same shape as SSE. Big integers are decimal strings. The complete historical trade log is `trades.ndjson` in the state directory. It contains hashes and outcomes, not keys, passwords or raw signed transactions.

The server binds only to loopback, rejects requests carrying `Origin`, offers no CORS and has no state-changing endpoint. A frontend-facing backend must authenticate wallet ownership, isolate each user's rules/process, rate-limit requests and protect opportunity data. It can call `Engine.start()` and `stop()` and subscribe to `state` events. That backend, not a static IPFS page, holds the encrypted keeper wallet and runs the loop. The static page should use the confirmed deployment handoff and ABI, never invented addresses.

Stopping prevents new submissions; it does not cancel a transaction already in the relay. Restart with the same state directory to resume monitoring. The journal has an exclusive `engine.lock`; after an unclean stop, the operator verifies the old process has stopped before removing the stale lock. Never delete `state.json` to resolve an uncertain submission. If a sender's nonce was consumed externally, reconcile receipts/private relay status before manually repairing the journal. Restrict filesystem access to this directory and keystore.

The CLI supports encrypted JSON keystores. Embedders may instead inject a signer exposing `address`, `signTransaction(tx)` and `signMessage(message)` for a hardware or remote signing service. Private submission uses the trading signer for the Flashbots authentication header; it is never transmitted to the relay. Ethereum is the only enabled live chain. Other chains need a reviewed cost model (including data fees where applicable), actual dependencies and a private transport before enabling live execution.
