# Security assumptions and review handoff

This is an implementation self-review and test inventory, **not an independent audit**. The approved workflow requires a separate adversarial contributor to review accepted source and the generated manifest before deployment. No Slither/Mythril run or independent approval is claimed. Service publication, source attestation, policy admission and signed-artifact linkage belong to later services.

## Protected properties

- The entry point locks before external reads/calls. Exactly one callback is accepted from the chosen configured lender, in the expected phase, with the exact encoded trade hash. Aave's initiator must be the executor. Asset, amount and Balancer array lengths are checked. Repeated callbacks fail.
- The state machine stays locked through loan repayment, allowance cleanup, cost/profit transfers and recovery. All user/admin mutators require idle state. V4 has a separate one-shot manager/request binding. Hooks cannot start another loan or alter rules during execution.
- Two to four connected typed swaps are enforced, with distinct intermediate tokens and a return to the borrowed asset. Target/venue and V4-hook permissions are explicit. Minimum outputs are positive. V2/V3 recipients and approval spenders are constructed internally.
- Actual token balance changes determine swap output. Every input must be fully consumed. Existing balances remain intact. The final route output must exceed principal and actual fee, and post-lender balance must demonstrate that repayment happened before profit is paid.
- Allowances are exact and reset to zero. Optional-return and reset-first ERC20 behavior is supported. False-return, taxed transfers, rebasing and unexpected deltas fail closed. No user ERC20 balances are pulled or deposits maintained.
- The minimum applies to user profit after reimbursement and operator fees. A keeper cannot lower it or exceed the user's cost/size/gas cap. Recipient, nonce and deadline are bound into the callback commitment. The engine checks chain IDs and signed transaction fields separately.
- Constructors work without external code present. There is no proxy, linked public library, external initializer, delegatecall, callcode, selfdestruct or arbitrary low-level execution endpoint. Only ERC20 operations use low-level CALL for optional-return compatibility.

## Explicit trust and limitations

**Owner.** The launch owner can pause, choose/change the operator, enable/disable venues/hooks, install each lender once, recover accidental idle tokens while paused, and transfer ownership in two steps. A malicious owner can approve malicious dependencies or censor execution. Users never deposit, and the explicit balance accounting does not grant owner-approved routers access to user wallets. Use an appropriately managed owner account. The constructor receives it explicitly, not from factory caller identity.

**Cost authorization.** `cost` is a caller-provided value within a user's explicit bound. The contract does not claim to reconstruct total receipt gas, private tips or token/ETH prices. An authorized keeper can collect an inflated reimbursement up to that bound if the trade still satisfies the user's minimum. The owner-run engine uses conservative estimates, exact-output conversion quotes, EIP-1559 upper bounds and final full simulation. It does not reimburse actual gas retrospectively. A user requiring trustless actual-cost verification needs a different agreed economic design.

**Protocols and tokens.** Lenders, approved routers, quoters, pool managers and hooks must be verified on the correct chain. Protocol proxies may change behavior. Token code may lie about balances, have administrative seizure, pause or blocklist functionality, or become nonstandard later. Code length and successful simulation do not remove those risks. All nonzero hooks require explicit review; quote behavior can differ by sender. Partial V3/V4 fills and native V4 currency routes intentionally revert.

**Price source.** Only pool reserves/on-chain quoters are used. Pool spot state is not used to grant collateral credit or release deposited user funds, but conversion-pool manipulation can distort reimbursed costs. Token permissions, user cost caps, liquidity selection, conversion margin and exact execution simulation limit exposure; they do not make spot prices manipulation-proof. No off-chain oracle is substituted for the requested on-chain prices.

**Private execution.** The contract cannot determine whether a transaction was public. The engine enforces private-only submission through a distinct restricted transport and disables public retries. A relay can still leak, censor or delay a transaction. Block/time deadlines and minimum outputs protect value, not inclusion or wasted gas. The owner must run the engine, secure the sender, fund gas, maintain the journal and monitor errors.

**Search and scaling.** Pools are explicitly reviewed/configured. The engine finds closed routes within that set, with bounded work and a sampled optimum. It does not guarantee positive opportunities, all-market coverage or profit. A slow RPC can make every scan stale; the result is no submission. To scale, partition registries/senders and add tested RPC batching/caching without relaxing block consistency. Mainnet costs cannot be reused unchanged for rollups.

## Concrete handoff findings

1. The workflow contains a malformed Morpho address. README records the official/cross-checked canonical address. The owner must explicitly install the intended deployment, and the reviewer should confirm this correction against accepted launch policy.
2. Lenders/venues/hooks start unset. The constructor needs only `$owner`; no engine signer or router address is fabricated. After-launch actions are mandatory and documented. The manifest must grant ownership to the launch owner and deploy only `FlashLoanArbitrage`.
3. V4 manager/quoter/hook selections, engine sender, user and actual reviewed pool registry are runtime choices supplied by the owner/users. There is no deploy-time placeholder or automated approval transaction.
4. Direct liquidation strategies and additional-chain live transports are outside the implemented swap executor; the engine supports configured liquidation-related pool dislocations, not borrower liquidation calls. Future adapters need implementation, cost analysis and independent review.
5. Independent source/manifest review, production router/hook fork tests, source publication and service deployment remain outstanding workflow stages. The local/fork checks establish the specific tested properties, not audit completion.

The reviewer should challenge callback phase transitions, malicious-token payout reentrancy, lender refusal to pull repayment, interrupted V4 settlement, cost inflation within authorized caps, expired private transactions, signer/nonce collisions, dependency upgrades, and old receipts after a reorg. These are the boundaries with the highest practical impact.
