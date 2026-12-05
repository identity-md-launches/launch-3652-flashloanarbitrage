# Flash loan arbitrage

An Ethereum executor and an owner-run Node.js engine. The executor borrows from Morpho Blue, Balancer V2 or Aave V3, performs two to four swaps, repays in the same transaction, reimburses bounded execution costs, and distributes the remaining profit: 90% to the user and 10% to the operator. Failed repayment, slippage or a below-threshold user payout reverts the entire transaction.

This contribution supplies implementation, tests, ABI exports and operating documentation. The separate manifest and independent review assignments precede deployment. Publishing, hosting the engine, the website, IPFS/ENS, source publication and production deployment are service/owner responsibilities; no transaction was broadcast to a live chain by this contribution. No launch token, pool, proxy or `launch.json` is produced here.

## Check locally, without network

Requires Foundry with Solidity **0.8.26**, and Node.js 22 or newer. All Solidity test support and JavaScript dependencies are included as ordinary files. There is no install step or submodule.

```sh
forge build
FOUNDRY_FUZZ_SEED=0x0bdd2dd1ae46407c96f4ded4d198c12bcc80ad9fa80b35df8851656127cb0df0 forge test
forge fmt --check
node --test engine/test/*.test.mjs
node scripts/export-abi.mjs
```

`foundry.toml` pins the compiler, Cancun EVM, optimizer, IR compilation and `bytecode_hash = "none"`. FFI and filesystem cheatcode permissions are not enabled. Tests do not read or mutate environment variables. Network-dependent lender integration tests are isolated under the opt-in `integration` profile; see [verification](docs/verification.md).

## Contract and deployment parameters

The sole application is [FlashLoanArbitrage](src/FlashLoanArbitrage.sol). Its nonpayable constructor takes **one address, `initialOwner`**, filled with **`$owner`** by the manifest assignment. It makes no external calls, and never assigns authority to the factory or `tx.origin`. The initial operator is the same owner. The contract starts paused, with unconfigured lenders and empty venue/hook permissions.

Lenders are installed once, independently, after deployment. An unset lender fails with `NotConfigured`; a second installation fails with `AlreadyConfigured`. This supports audited deployments on other chains without reusing mainnet addresses by accident. There is no upgrade mechanism. Replacing an installed lender requires a new executor.

**Address discrepancy:** the workflow's Morpho literal, `0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37dFcbB`, is not a valid 20-byte address. It was not padded or silently used. Morpho's [official address list](https://docs.morpho.org/developers/contracts/addresses/) identifies Ethereum Morpho Blue as **`0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb`**. That address was independently checked for code, its domain separator and actual forked flash-loan behavior. The owner must review and install it; this discrepancy remains a manifest/review handoff item.

## After launch

The owner obtains the confirmed executor address from the deployment handoff. Configuration is deliberate; the engine cannot trade until it is complete.

| Action | Who / value / source |
|---|---|
| `configureLender(0, target)` | Owner; reviewed Morpho Blue address above, from official protocol deployments. One-time. |
| `configureLender(1, target)` | Owner; Ethereum Balancer V2 Vault `0xBA12222222228d8Ba445958a75a0704d566BF2C8`, from the approved workflow. One-time. |
| `configureLender(2, target)` | Owner; Ethereum Aave V3 Pool `0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2`, from the approved workflow. One-time. |
| `setVenue(kind, target, true)` | Owner while paused; review each actual V2 Router02 (`kind=0`), V3 **SwapRouter02** (`1`), or V4 PoolManager (`2`) against the launch chain. No arbitrary router calldata. |
| `setHook(hook, true)` | Owner while paused; review every nonzero V4 hook, its permissions, code, upgrade powers and gas behavior before enabling. No-hook pools need no hook permission. |
| `setOperator(recipient)` | Optional owner action while paused; defaults to launch owner. Use the requester's actual operator recipient. The rate is permanently 10%. |
| `setRouteToken(token, true)` | Each user; allow every intermediate token the user intends to trade. The loan asset is authorized through that user's rules. |
| `setRules(loanToken, rules)` | Each user; set their actual engine sender, minimum user profit, maximum loan size, maximum token-denominated cost reimbursement, maximum transaction gas price, and `enabled=true`. No token deposit or user ERC20 approval is needed. |
| `setPaused(false)` | Owner, after lenders, venues, hooks, tokens, engine configuration and independent review are ready. |

All address settings reject absent code when activated. Code existence is an initial check, not an audit or proof of protocol identity. Owner changes to venues/hooks/operator require pausing; ownership transfer is two-step. Ownership transfer does **not** automatically change the operator recipient.

Users revoke through `revokeRules(loanToken)`, edit their token permissions, or invalidate pending calldata through `invalidateNonce()`. Every rule/token change increments their nonce. Each successful trade also consumes one nonce. Only the user or their selected executor can spend that authorization, and profit always goes to the named user. An executor cannot lower user rules or exceed their size, cost or gas-price caps.

## Profit accounting

Every amount is an integer in the **loan token's native smallest units**. Token decimals are never assumed by the contract.

```text
gross profit    = measured final swap output - loan principal - actual lender fee
net profit      = gross profit - authorized execution-cost reimbursement
operator profit = floor(net profit / 10)
user profit     = net profit - operator profit
required        = max(user rules minimum, trade minimum)
```

The user payout must be positive and at least `required`. Rounding dust goes to the user. The caller receives `cost`, the operator receives its share, and the user receives theirs **only after the lender returns and repayment is checked**. If any transfer fails, everything reverts. Pre-existing executor balances and intermediate-token dust cannot fund a losing trade.

Pool and hook fees are already reflected in measured swap outputs. Actual Aave/Balancer callback fees are bounded by `maxLoanFee`; Morpho charges zero for this API. The engine reads mutable fees from chain instead of assuming Balancer remains free or Aave always charges 5 bps. Morpho and Aave pull exact repayment allowances; Balancer receives repayment inside its callback. All allowances are reset to zero.

**Execution costs are a bounded reimbursement, not an on-chain gas oracle.** The engine budgets padded estimated gas at `maxFeePerGas`, including the priority fee paid to the block producer. It does not also send a direct coinbase bribe. For WETH loans this is a direct wei-to-WETH conversion. Other loan assets require an on-chain exact-output pool path that buys the needed wrapped native currency, plus a 10% conversion margin by default. The user explicitly trusts their selected executor up to `maxCost`. A caller who supplies false costs or bypasses the engine can misstate economic profitability; the contract cannot independently measure a receipt's total ETH cost in arbitrary tokens. Unspent reimbursement belongs to the gas payer. See [security assumptions](docs/security.md).

## Engine operation

Copy [config.template.json](engine/config.template.json) to a local config and replace all `null` fields with confirmed addresses. Populate the reviewed tokens and pools; the incomplete template is intentionally rejected. Obtain the user's on-chain rules and match the configured `sender` to the engine wallet. Do not commit keys, encrypted keystores, passwords or private RPC credentials.

```sh
node engine/cli.mjs --config engine/config.local.json --once --no-status
node engine/cli.mjs --config engine/config.local.json
```

Both commands default to simulation only. For private execution, the owner runs the engine on their own server with an encrypted JSON keystore and its password through an inherited file descriptor:

```sh
node engine/cli.mjs --config engine/config.local.json --live \
  --keystore /secure/engine.keystore.json --password-fd 3 3</secure/password
```

The engine does not read an environment file, discover wallets, approve user tokens or configure the contract. It reads only the explicit configuration and, in live mode, the explicitly supplied keystore/password descriptor. Fund that sender with ETH for gas. Keep one engine per sender, with a persistent state directory. Live execution currently supports Ethereum mainnet via the Flashbots Protect private-transaction API. Public transaction submission is absent from the read transport and there is no fallback on relay failure.

On every observed head, the engine clears old opportunities, reads pools at the same block, assembles simple two-to-four-leg cycles and searches bounded loan sizes. It favors Morpho, then Balancer, then Aave, with full simulation on each fallback. Only candidates that pass the user's threshold after all costs and the operator share can be submitted. Estimated gas is padded 25%; final calldata, caller, gas ceiling and conservative gas price are simulated again. Signed bytes are checked against that transaction and the head is rechecked before submission. Trades expire after the next block and after 36 seconds; the on-chain maximum validity is five blocks.

The default builder-tip budget is at most 20% of gross, well below contested 90–99.5% bidding. All-blue-chip cycles are excluded unless they concern an explicitly reviewed new venue/launch or liquidation dislocation. Long-tail tokens, V4 hooks and new venues remain owner/user-reviewed inputs. Configuration is a pool registry, not a promise to discover every market automatically. The numerical optimizer chooses the best sampled integer size; arbitrary hooks can make global optimization impossible.

The engine's read-only `/status` and `/events` SSE endpoints bind to `127.0.0.1:8787`, with no CORS or remote controls. The frontend assignment can consume the exported `Engine` start/stop API through an authenticated owner-hosted service; add TLS, wallet authentication and user isolation before exposing it. IMD does not host this service. A browser wallet must authorize on-chain rules; no browser stores the keeper key. See [engine configuration and API](docs/engine.md).

## Operational boundaries

- Supported execution is ERC20 V2 swaps, SwapRouter02 V3 swaps and V4 PoolManager swaps with reviewed hooks. V4 native currency, partial input consumption, fee-on-transfer, rebasing and callback-changing-balance tokens are excluded. Use WETH for ETH routes.
- Liquidation-dislocation pools can be targeted for arbitrage. Direct debt liquidation calls, borrower discovery, universal exchange coverage and an automatic new-token approval service are not implemented. They require separate reviewed strategy work; categorizing a pool is not a liquidation strategy.
- The engine architecture separates chain configuration, quotes, strategy selection, signing and private transport. Arbitrum, Base, Optimism, zkSync Era, BNB Chain, Polygon, Avalanche, Linea and Scroll require their own verified deployments and cost/private-submission adapters. L2 data fees and zkSync compiler differences are not supported by the mainnet cost model; live mode refuses other chains.
- A successful simulation is not an inclusion guarantee. State/fees/hooks can change; bounds make the transaction revert. Reverts still cost the sender gas if included. Private transport reduces exposure but cannot enforce relay behavior on chain.
- Owner powers, dependency trust, cost conversion and remaining review responsibilities are explicit in [security.md](docs/security.md). Passing tests is not an independent security audit. The separate adversarial review remains required before release.
