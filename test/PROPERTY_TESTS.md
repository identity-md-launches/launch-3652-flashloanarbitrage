# FlashLoanArbitrage property tests

Run the complete offline suite with the verifier's seed:

```sh
forge build
FOUNDRY_FUZZ_SEED=0x0bdd2dd1ae46407c96f4ded4d198c12bcc80ad9fa80b35df8851656127cb0df0 forge test -vv
```

The new tests supplement `FlashLoanArbitrage.t.sol`; production contracts and existing mocks are unchanged. They use the already vendored forge-std and require no network, environment secrets or additional dependencies. Fuzz counts and invariant bounds live in inline comments in the test files.

| File | Properties |
| --- | --- |
| `properties/FlashLoanArbitrage.fuzz.t.sol` | 1,000 cases per fuzz property: lender fees, cost reimbursement, after-fee minimums, rounding, overlapping payout recipients, measured output, two to four mixed-venue legs, donated balances, malformed routes/callbacks, failed repayments/payouts, token return conventions, deadlines and user caps. The payout model (`_split` in the fixture) takes the operator's 10% from measured gross profit and charges the declared cost to the user's 90%; dedicated properties show a declared cost, by keeper or self-executing user, never changes the operator share and is rejected once it reaches the user's share. Covers 6-, 8- and 18-decimal loan assets, token-specific authorization, global user nonces and V4 signed-delta boundaries. |
| `properties/FlashLoanArbitrage.lenders.t.sol` | 1,000 random 16-step sequences of owner/outsider `configureLender` calls and pause toggles against a model of the brief's rule: slots can be replaced or cleared only until the first unpause, are write-once afterwards (pausing again does not reopen them), always hold distinct live contracts other than the executor, and are never writable while unpaused or by a non-owner. |
| `properties/FlashLoanArbitrage.reentry.t.sol` | 1,000 cases per property: all 13 user/admin entry points reject with `Busy` during external calls. A callback probe is both owner and pending owner, so an authorization rejection cannot disguise an absent lock. Checks the phases actually reached during swaps, lender repayment, payouts and recovery. |
| `properties/FlashLoanArbitrage.wallet-gas.t.sol` | The supplied `WalletGas` helper binary-searches the minimum successful call gas and compares return data and events against a generously funded call. Covers `executeArbitrage` through all lenders, V2/V3 and first/intermediate/final V4 legs, and `recoverToken`, including optional-return/reset-first tokens. These entry points reach the low-level ERC20 failure handling in `TokenOps`. |
| `invariant/FlashLoanArbitrage.invariant.t.sol` | 256 sequences, each 64 actions long, plus a deterministic handler exercise proving successful trades, rejected trades and recovery are reachable. |

The invariant handler maintains a separate balance ledger for four tokens and 14 participants: the executor, router, V4 manager, three lenders, two users, two keepers, two possible owners, operator and outsider. Only the handler's selected actions are fuzz targets. Test mocks are not independently callable by the invariant engine.

After every action, the invariant checks:

- Every participant's balance matches the ledger, and the sum equals the token supply. Minting occurs only during fixture funding and the recorded donation action.
- Successful arbitrage obtains its surplus from venues, pays the selected lender its actual fee, reimburses the caller and distributes the remaining profit. Donations and intermediate dust remain intact until authorized recovery.
- Rejected execution cannot consume a nonce, change balances, preserve a partial repayment or pay any beneficiary. The handler records unexpected successes, reverts and rejection reasons as persistent failures rather than silently swallowing them.
- No allowance remains to any tracked participant; both executor and manager return to their idle states.
- Rules, route permissions, venue permissions, ownership, pending ownership, operator, pause state, loan counts and user nonces match independently tracked actions. Lender installations remain unchanged and locked: a handler action has the owner try to replace, swap or clear each installed slot, paused or unpaused, and requires `AlreadyConfigured` / `InvalidConfiguration`.
- Replays, unsolicited callbacks, unauthorized administration and dependency reentry cannot alter the model.

Actions mix trades with donations, partial/complete recovery, pausing, rule replacement/revocation, token permission changes, nonce invalidation, two-step ownership transfer, operator/venue changes and adversarial attempts. Deep-failure and reentry actions restore legitimate authorization first, so arbitrary pause/revoke sequences do not prevent coverage of swap, repayment and payout boundaries. The ordinary trade action respects current permissions and checks the corresponding rejection when disabled.

Failure fuzz tests compare all tracked balances, supplies, allowances, lender loan counts, user nonces and executor phase before and after each rejected call. Boundary tests retry valid calldata afterward to check that failure does not leave a lock or consume authorization.

The local protocol doubles reproduce the callback and repayment conventions used by the executor and create deterministic swap surpluses. Their rates are raw token-unit ratios, not economic price predictions. Synthetic liquidity is deliberately large; fuzz bounds keep mock rate multiplication within uint256, including the int128 V4 limits. The tests do not establish live pool liquidity, profitable opportunities, private relay behavior or production hook compatibility. No fork block or RPC was supplied for this assignment, so no new live-state fork run is claimed; deployment-specific lender/router/hook fork checks remain a separate validation requirement.
