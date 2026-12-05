import test from 'node:test';
import assert from 'node:assert/strict';
import { v2Out, v2In, ceilDiv, splitProfit, passesProfit, optimizeSize } from '../math.mjs';

test('V2 quotes preserve raw decimals and exact-output inversion rounds safely', () => {
  const reserveEth = 100n * 10n ** 18n, reserveUsdc = 300000n * 10n ** 6n;
  const output = v2Out(10n ** 18n, reserveEth, reserveUsdc, 30n);
  assert.equal(output, 2961474103n);
  const input = v2In(output, reserveEth, reserveUsdc, 30n);
  assert.ok(input <= 10n ** 18n);
  assert.ok(v2Out(input, reserveEth, reserveUsdc, 30n) >= output);
  assert.ok(v2Out(input - 1n, reserveEth, reserveUsdc, 30n) < output);
  assert.throws(() => v2In(reserveUsdc, reserveEth, reserveUsdc, 30n));
});
test('threshold is user profit after reimbursement and operator fee', () => {
  assert.deepEqual(splitProfit(100n, 10n), { user: 80n, operator: 10n, net: 80n });
  assert.equal(passesProfit(100n, 10n, 81n, 1n, 2000), false);
  assert.equal(passesProfit(100n, 10n, 80n, 1n, 2000), true);
  // A declared cost never lowers the operator share; one the user's 90% cannot carry pays nobody.
  assert.deepEqual(splitProfit(100n, 89n), { user: 1n, operator: 10n, net: 1n });
  assert.deepEqual(splitProfit(100n, 90n), { user: 0n, operator: 0n, net: 0n });
  assert.deepEqual(splitProfit(100n, 99n), { user: 0n, operator: 0n, net: -9n });
  assert.deepEqual(splitProfit(-5n, 3n), { user: 0n, operator: 0n, net: -8n });
  assert.equal(passesProfit(100n, 90n, 0n, 0n, 2000), false);
  assert.equal(passesProfit(100n, 10n, 1n, 90n, 8999), false);
  assert.equal(passesProfit(10n, 10n, 0n, 0n, 2000), false);
  assert.equal(splitProfit(11n, 0n).user, 10n);
});
test('integer optimizer searches interior optima and handles reverting samples', async () => {
  const best = await optimizeSize(async x => ({ score: 10000n - (x - 73n) ** 2n }), 1n, 200n);
  assert.ok(best.amount >= 72n && best.amount <= 74n);
  const recovered = await optimizeSize(async x => { if (x < 10n) throw Error('illiquid'); return { score: x }; }, 1n, 20n);
  assert.equal(recovered.amount, 20n);
  assert.equal(await optimizeSize(async () => { throw Error('revert'); }, 1n, 2n), null);
});
test('no floating point or unsafe cost rounding', () => {
  assert.equal(ceilDiv(11n, 10n), 2n);
  const huge = 10n ** 45n;
  assert.equal(splitProfit(huge + 1n, 0n).user, 9n * 10n ** 44n + 1n);
});
