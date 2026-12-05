# Executor ABI

`FlashLoanArbitrage.json` is the unmodified compiler ABI, exported using:

```sh
node scripts/export-abi.mjs
```

It includes the constructor, functions, custom errors and events. Constructor encoding is one static `address initialOwner` (`$owner`). No dynamic constructor values or initialization call is required by the deployment factory.

## Trade encoding

`executeArbitrage(Trade)` returns `uint256 userProfit`. The nested tuple is in this exact declaration order:

| Trade field | Type | Meaning |
|---|---|---|
| user | address | Rule owner and user-profit recipient. |
| loanToken | address | ERC20 borrowed and returned; all accounting uses this token. |
| lender | uint8 | 0 Morpho, 1 Balancer V2, 2 Aave V3. |
| amount | uint256 | Borrowed amount in raw units. |
| maxLoanFee | uint256 | Upper bound on the actual callback fee. |
| minNetProfit | uint256 | User-profit floor after costs and the operator share; user rules may impose more. |
| cost | uint256 | Bounded loan-token reimbursement to the transaction caller, paid from the user's 90% share. |
| deadline | uint256 | Last allowed Unix timestamp, inclusive. |
| validUntilBlock | uint256 | Last allowed block, inclusive; at most five ahead when called. |
| nonce | uint256 | Current `nonces(user)`, invalidated by rule changes or a successful trade. |
| legs | Leg[] | Two to four connected swaps, returning to the loan token. |

Each `Leg` is `(uint8 venue, address target, address tokenIn, address tokenOut, uint256 minAmountOut, bytes data)`.

- V2 (`venue=0`): `data="0x"`; the executor builds the two-token path and forces itself as recipient.
- V3 (`1`): `data=abi.encode(uint24 fee)`; the executor uses SwapRouter02's exactInputSingle without a tuple deadline. The outer trade enforces expiry.
- V4 (`2`): `data=abi.encode(PoolKey key, bytes hookData)`, where `PoolKey` is `(address currency0, address currency1, uint24 fee, int24 tickSpacing, address hooks)`. Currency addresses are sorted; token direction is inferred. The executor authenticates the unlock callback, rejects partial input use, settles input and takes output before returning.

Each leg consumes the actual output of the preceding leg, never a caller-specified amount or a router's return value. User-selected intermediate tokens must be individually allowed. No arbitrary target calldata, recipient, spender, ETH value or delegatecall is accepted.

`Rules` is `(address executor, uint256 minNetProfit, uint256 maxAmount, uint256 maxCost, uint256 maxGasPrice, bool enabled)`. Rules are written by their user via `setRules(loanToken, rules)` and revoked separately. All modifications emit events.

## Events and failures

`ArbitrageExecuted` identifies user/token/lender in indexed fields and includes nonce, principal, actual loan fee, gross profit, cost, operator profit and user profit, where `operatorProfit = grossProfit / 10` and `userProfit = grossProfit - operatorProfit - cost`. The engine treats a canonical successful receipt and its event as confirmation, not an RPC submission response.

`InsufficientProfit(userProfit, minimum)` covers unprofitable or below-threshold execution. `FeeTooHigh`, `Slippage`, `PartialSwap`, `LoanNotReceived` and `LoanNotRepaid` cover settlement bounds. `InvalidCallback` rejects unsolicited, repeated or altered lender/V4 callbacks. `Unauthorized`, `Paused`, `InvalidNonce` and `Expired` are authorization/lifecycle failures. `NotConfigured` and `AlreadyConfigured` distinguish unset and frozen lender settings; `lendersLocked()` is false until the first unpause, while the owner may still correct a slot. `TokenOps` errors reject failed/false ERC20 calls or unequal transfer deltas. All errors revert atomically; none silently skip a swap.
