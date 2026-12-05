import test from 'node:test';
import assert from 'node:assert/strict';
import { config, rawConfig, addr } from './helpers.mjs';
import { validateConfig } from '../config.mjs';
import { enumerateRoutes, PoolReader } from '../pools.mjs';

test('configuration fails closed on missing addresses, floating amounts, unknown tokens and public live transport', () => {
  for (const mutate of [c => c.executor = null, c => c.executor = addr(0), c => c.minAmount = 1.5,
    c => c.tokens[0].decimals = 6, c => c.maxBuilderTipBps = 9000,
    c => c.pools[0].token1 = addr(999), c => c.pools[1].id = c.pools[0].id,
    c => delete c.tokens[0].blueChip, c => c.pools[1].address = c.pools[0].address]) {
    const c = rawConfig(); mutate(c); assert.throws(() => validateConfig(c));
  }
});
test('route enumeration avoids repeated pools/tokens and contested blue-chip cycles', () => {
  const c = config(); assert.equal(enumerateRoutes(c).length, 2);
  c.tokens[1].blueChip = true; assert.equal(enumerateRoutes(c).length, 0);
  c.pools[1].category = 'new-venue'; assert.equal(enumerateRoutes(c).length, 2);
  c.maxRoutes = 1; assert.equal(enumerateRoutes(c).length, 1);
});
test('route enumeration supports three and four hops with a bounded board', () => {
  const c = config();
  c.tokens.push({ address: addr(3), blueChip: false }, { address: addr(4), blueChip: false });
  c.pools.push({ ...c.pools[0], id: 'b-c', token0: addr(2), token1: addr(3) },
    { ...c.pools[0], id: 'a-c', token0: addr(1), token1: addr(3) },
    { ...c.pools[0], id: 'c-d', token0: addr(3), token1: addr(4) },
    { ...c.pools[0], id: 'a-d', token0: addr(1), token1: addr(4) });
  const routes = enumerateRoutes(c);
  assert.ok(routes.some(r => r.length === 3)); assert.ok(routes.some(r => r.length === 4));
  assert.ok(routes.every(r => r.length <= 4 && new Set(r.map(s => s.pool.id)).size === r.length));
});
test('snapshots and quote calls use one explicit block and cache reserves', async () => {
  const c = config(), blocks = [];
  const rpc = { async call(_to, _abi, method, _args, block) { blocks.push(block); assert.equal(method, 'getReserves'); return [1000n, 2000n]; } };
  const reader = new PoolReader(rpc, c), snap = await reader.snapshot('0x99');
  const step = { pool: c.pools[0], tokenIn: addr(1), tokenOut: addr(2) };
  assert.equal(await reader.quote(step, 100n, snap), 181n);
  assert.equal(await reader.quote(step, 181n, snap, true), 100n);
  assert.deepEqual(blocks, ['0x99', '0x99']);
});
test('non-native costs quote exact-output path in reverse and add a conservative margin', async () => {
  const c = config(); c.loanToken = addr(2); c.costPath = [{ pool: 'one', tokenOut: addr(1) }];
  const reader = new PoolReader({}, c), snap = { block: '0x1', reserves: new Map([['one', [1000000n, 2000000n]]]), quotes: new Map() };
  const cost = await reader.nativeCost(1000n, snap);
  assert.equal(cost, 2210n);
});
test('V3/V4 quote encodings choose exact input/output and honor hook data', async () => {
  const c = config(), calls = [];
  const rpc = { async call(to, abi, method, args, block) { calls.push({ to, method, args, block }); abi.encodeFunctionData(method, args); return [123n]; } };
  const reader = new PoolReader(rpc, c), snap = { block: '0x9', quotes: new Map() };
  const p = { ...c.pools[0], type: 'v3', quoter: addr(30), fee: 3000 };
  await reader.quote({ pool: p, tokenIn: addr(1), tokenOut: addr(2) }, 100n, snap);
  await reader.quote({ pool: p, tokenIn: addr(1), tokenOut: addr(2) }, 100n, snap, true);
  const v4 = { ...p, id: 'v4', type: 'v4', key: { currency0: addr(1), currency1: addr(2), fee: 3000, tickSpacing: 60, hooks: addr(40) }, hookData: '0x1234' };
  await reader.quote({ pool: v4, tokenIn: addr(1), tokenOut: addr(2) }, 100n, snap);
  assert.equal(calls[0].method, 'quoteExactInputSingle'); assert.equal(calls[1].method, 'quoteExactOutputSingle');
  assert.equal(calls[2].args[0][3], '0x1234'); assert.ok(calls.every(call => call.block === '0x9'));
});
