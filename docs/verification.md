# Verification

The offline suite covers profitable and losing trades, two/three/four legs, all three lender repayment paths, V2/V3/V4, both packed V4 delta directions, reviewed/unreviewed hooks, malformed/duplicate/missing callbacks, partial loans and swaps, deadlines, size/cost/gas caps, unauthorized calls, revocation, nonce replay, payout accounting, idle-token preservation, reentrancy and ERC20 edge behavior. Fuzzing checks conservation and integer rounding across different sizes, profits, costs and lenders using the assignment's seed. Regression tests added after the independent review cover: a self-executing user who cannot reduce the operator's 10% through a declared cost, lender slots that are correctable only before the first unpause, tokens that reject a zero approval as loan token and route input, a leftover allowance that is reset or fails closed, and an operator the loan token refuses until the owner replaces it.

The Node suite checks raw-unit quote math, exact-output gas conversion, operator-fee thresholds, contested bidding rejection, bounded size search, pool routes/encodings, block snapshots, same-height reorg invalidation, final calldata simulation, lender fallback, signed-transaction integrity, private-only transport, uncertain submissions, nonce blocking, cancellation, receipt finality and durable journal identity/locking.

```sh
forge build
FOUNDRY_FUZZ_SEED=0x0bdd2dd1ae46407c96f4ded4d198c12bcc80ad9fa80b35df8851656127cb0df0 forge test -vv
forge fmt --check
node --test engine/test/*.test.mjs
```

## Mainnet lender compatibility

On Ethereum block **26,565,506**, all three integration tests passed against actual deployed lender code using WETH:

- `test_mainnetMorphoActualLoanAndRepayment`
- `test_mainnetBalancerActualLoanAndRepayment`
- `test_mainnetAaveActualLoanAndRepayment`

These tests run flash loans and repayments on an ephemeral fork. Swaps use a funded mock router with a profitable rate; they do **not** demonstrate a real market arbitrage. No live transaction is sent. They check executor residual balances and cleared allowances after the real lenders return. Mainnet code/identity reads also verified WETH, the supplied Aave/Balancer addresses and the corrected Morpho address. Aave reported a 5-bps premium at the observed state; the engine reads it dynamically. During the review revision the seven fork tests passed again at the then-current head, and the pool's premium was observed to round up (`flashLoanSimple` of 100000000000000001 wei WETH charged 50000000000001), which is why the engine bounds the Aave fee with `ceil(amount * premium / 10000)`.

Four further checks passed at the same block in `MainnetSwapsTest`: an actual Uniswap V2 WETH/USDC swap, an actual V3 500-fee-tier swap, an actual V4 500-fee/10-tick-spacing no-hook pool unlock/swap/settlement, and a real losing V2 round trip that reverts and rolls back repayment. The successful cases use a funded mock return leg to create a deterministic profit, so they establish protocol ABI/settlement compatibility, not a profitable live strategy. The V4 manager/quoter code and pool were verified on chain before use; those test constants are not automatic production configuration.

The independent offline suite never requires RPC access. To reproduce the optional fork checks using an archive-capable Ethereum reader:

```sh
FOUNDRY_PROFILE=integration forge test \
  --fork-url https://eth.llamarpc.com \
  --fork-block-number 26565506 -vv
```

The public RPC label above is the chain source reference; availability and historical-state support depend on the reader used. There are no endpoint credentials in this repository. The contribution run used its authorized read-only chain provider.

## Dependency/interface references

- [Morpho deployment addresses](https://docs.morpho.org/developers/contracts/addresses/) and [flash-loan flow](https://docs.morpho.org/learn/concepts/flashloans/).
- [Aave V3 flash loans](https://aave.com/docs/aave-v3/guides/flash-loans) and [callback interface](https://github.com/aave/aave-v3-core/blob/master/contracts/flashloan/interfaces/IFlashLoanSimpleReceiver.sol).
- [Balancer V2 flash loans](https://github.com/balancer/docs/blob/main/docs/guides/arbitrageurs/flash-loans.md).
- [Uniswap V4 flash accounting](https://developers.uniswap.org/docs/protocols/v4/concepts/flash-accounting) and [quoter interface](https://github.com/Uniswap/v4-periphery/blob/main/src/interfaces/IV4Quoter.sol).
- [Flashbots private transaction API](https://docs.flashbots.net/flashbots-protect/additional-documentation/eth-sendPrivateTransaction).

Source-level self-review and compiler warnings were inspected. Independent review and protocol/hook-specific production fork coverage remain separate from this evidence.

## Additional local integration harness

`forge build && node scripts/test-engine-integration.mjs` connects the real Node reader, pool quotes, optimizer and encoded calldata to a disposable local Anvil chain, then checks loan repayment and all payouts. It uses only local test accounts and mock constant-product pools; it never submits to a live network. The harness is included but was **not run successfully in this contribution environment**: loopback RPC was blocked by the sandbox, and the escalation returned `approval request failed`. This limitation does not affect the offline unit suite or the mainnet read-only fork checks above.
