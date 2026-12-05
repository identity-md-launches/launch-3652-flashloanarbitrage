import test from 'node:test';
import assert from 'node:assert/strict';
import { Wallet, Transaction } from '../vendor/ethers.js';
import { Engine } from '../engine.mjs';
import { arb } from '../abi.mjs';
import { config, FakeRpc, FakePools, MemoryJournal, addr } from './helpers.mjs';

function fixture(options = {}) {
  const c = options.config ?? config(), rpc = new FakeRpc(c), pools = new FakePools(c), journal = new MemoryJournal();
  const engine = new Engine({ config: c, rpc, pools, journal, ...options });
  engine.on('diagnostic', () => {}); return { c, rpc, pools, journal, engine };
}
async function scan(f) { f.engine.running = true; await f.engine.tick(); await f.engine.runningScan; }

test('one-shot dry run returns the completed board before stopping', async () => {
  const f = fixture(); const result = await f.engine.once();
  assert.equal(result.opportunities.length, 2);
  assert.equal(f.engine.running, false); assert.equal(f.engine.opportunities.length, 0);
});

test('profitable scan prefers Morpho and simulates final gas and calldata at the observed block', async () => {
  const f = fixture(); await scan(f);
  assert.equal(f.engine.opportunities.length, 2);
  assert.equal(f.engine.opportunities[0].lender, 0);
  for (const sim of f.rpc.simulations) {
    assert.equal(sim.block, '0x64'); assert.equal(sim.tx.from, f.c.sender); assert.equal(sim.tx.to, f.c.executor);
    assert.equal(BigInt(sim.tx.gas), 375000n);
    // Estimated gas (not the padded limit) at the next block's highest base fee (9/8) plus the tip.
    assert.equal(sim.trade.cost, 300000n * 2_125_000_000n);
    assert.equal(sim.trade.validUntilBlock, 101n);
  }
  assert.equal(f.journal.pending, null);
});
test('full-execution failure falls back Morpho then Balancer then Aave with actual premium', async () => {
  const f = fixture(); f.rpc.rejectLenders.add(0); f.rpc.rejectLenders.add(1); await scan(f);
  assert.equal(f.engine.opportunities[0].lender, 2);
  const { amount, maxLoanFee } = f.rpc.simulations[0].trade;
  assert.equal(maxLoanFee, (amount * 5n + 9999n) / 10000n);
});
test('lender fee bounds round up like the lenders do', async () => {
  const f = fixture(); const lenders = await f.engine.lendersAt('0x64');
  assert.deepEqual(lenders.map(l => l.kind), [0, 1, 2]);
  // Aave V3 premium of 5 bps, values observed from the mainnet pool for non-round sizes.
  assert.equal(lenders[2].fee(100000000000000001n), 50000000000001n);
  assert.equal(lenders[2].fee(1234567890123456789n), 617283945061729n);
  assert.equal(lenders[2].fee(999n), 1n);
  assert.equal(lenders[2].fee(1000n), 1n);
  assert.equal(lenders[2].fee(2000n), 1n);
  assert.equal(lenders[0].fee(999n), 0n);
});
test('reimbursement stays below the padded worst case that gates the trade', async () => {
  // A cap that covers the reimbursement but not the padded limit at maxFeePerGas still rejects the trade.
  const c = config(); c.maxCost = 10n ** 15n;
  const blocked = fixture({ config: c }); await scan(blocked);
  assert.equal(blocked.engine.opportunities.length, 0);
  const d = config(); d.maxCost = 470000n * 3_000_000_000n;
  const open = fixture({ config: d }); await scan(open);
  assert.ok(open.engine.opportunities.length);
  for (const o of open.engine.opportunities) {
    assert.equal(o.cost, 300000n * 2_125_000_000n);
    assert.ok(o.cost < o.gasLimit * 3_000_000_000n);
  }
});
test('revoked rules, gas cap and unprofitable simulation produce no opportunity', async () => {
  for (const mode of ['disabled', 'gas', 'simulate']) {
    const f = fixture();
    if (mode === 'disabled') f.rpc.disabled = true;
    if (mode === 'gas') f.c.maxGasPriceWei = 1n;
    if (mode === 'simulate') f.rpc.failCalls = true;
    await scan(f); assert.equal(f.engine.opportunities.length, 0); assert.equal(f.journal.pending, null);
  }
});
test('new block and same-height reorg clear opportunities immediately during a slow scan', async () => {
  const f = fixture(); await scan(f); assert.ok(f.engine.opportunities.length);
  let release;
  f.pools.snapshot = () => new Promise(resolve => { release = resolve; });
  f.rpc.head.hash = `0x${'cd'.repeat(32)}`;
  await f.engine.tick(); assert.equal(f.engine.opportunities.length, 0);
  // Let the scan reach its asynchronous snapshot.
  await new Promise(resolve => setImmediate(resolve));
  f.rpc.head.hash = `0x${'ef'.repeat(32)}`;
  await f.engine.tick(); assert.equal(f.engine.opportunities.length, 0);
  release({ block: '0x64' }); await f.engine.runningScan;
  assert.equal(f.engine.opportunities.length, 0);
});
test('stop invalidates any in-flight scan and prevents new submissions', async () => {
  const f = fixture(); f.engine.running = true; const before = f.engine.generation;
  f.engine.stop(); assert.equal(f.engine.current(before), false); assert.equal(f.engine.opportunities.length, 0);
});
test('live private submission is durable before sending and timeout keeps nonce blocked', async () => {
  const wallet = Wallet.createRandom(), c = config(); c.sender = wallet.address.toLowerCase();
  let sent = 0, f;
  const relay = { async send(raw, until) {
    sent++; assert.ok(f.journal.pending); assert.equal(f.journal.pending.status, 'submission-uncertain');
    const tx = Transaction.from(raw); assert.equal(tx.to.toLowerCase(), c.executor); assert.equal(tx.chainId, 1n);
    const [trade] = arb.decodeFunctionData('executeArbitrage', tx.data); assert.equal(trade.validUntilBlock, until);
    assert.equal(f.rpc.simulations.at(-1).tx.data, tx.data);
    throw Error('ambiguous timeout');
  } };
  f = fixture({ config: c, signer: wallet, relay, live: true }); await scan(f);
  assert.equal(sent, 1); assert.equal(f.journal.pending.status, 'submission-uncertain');
  f.rpc.head.number = '0x65'; f.rpc.head.hash = `0x${'de'.repeat(32)}`;
  await f.engine.tick(); await f.engine.runningScan; assert.equal(sent, 1);
});
test('wrong signed payload cannot be submitted', async () => {
  const wallet = Wallet.createRandom(), c = config(); c.sender = wallet.address.toLowerCase(); let sends = 0;
  const signer = { address: wallet.address, signTransaction: tx => wallet.signTransaction({ ...tx, to: addr(999) }) };
  const f = fixture({ config: c, signer, relay: { async send() { sends++; } }, live: true });
  await scan(f); assert.equal(sends, 0); assert.equal(f.journal.pending, null); assert.equal(f.engine.status, 'scan-error');
});
test('stale head after signing prevents relay submission', async () => {
  const wallet = Wallet.createRandom(), c = config(); c.sender = wallet.address.toLowerCase(); let sends = 0, f;
  const signer = { address: wallet.address, async signTransaction(tx) { f.rpc.head.hash = `0x${'dc'.repeat(32)}`; return wallet.signTransaction(tx); } };
  f = fixture({ config: c, signer, relay: { async send() { sends++; } }, live: true });
  await scan(f); assert.equal(sends, 0); assert.equal(f.journal.pending, null);
});
test('pending receipt needs canonical hash and confirmations; reverted receipt is not profit', async () => {
  const f = fixture(); f.journal.pending = { hash: 'hash', nonce: 0, validUntilBlock: '101' };
  f.rpc.receipt = { blockNumber: '0x64', blockHash: 'orphan', status: '0x0', logs: [] };
  await f.engine.checkPending({ number: 101n }); assert.ok(f.journal.pending);
  f.rpc.receipt.blockHash = f.rpc.head.hash;
  await f.engine.checkPending({ number: 100n }); assert.ok(f.journal.pending);
  await f.engine.checkPending({ number: 101n }); assert.equal(f.journal.pending, null);
  assert.equal(f.journal.entries[0].type, 'reverted');
});
test('expired submission requires successful private cancellation before nonce reuse', async () => {
  const wallet = Wallet.createRandom(), c = config(); c.sender = wallet.address.toLowerCase(); let cancellation = false;
  const f = fixture({ config: c, signer: wallet, live: true, relay: { async cancel() { return cancellation; } } });
  f.journal.pending = { hash: 'hash', nonce: 0, validUntilBlock: '101' };
  await f.engine.checkPending({ number: 104n }); assert.ok(f.journal.pending);
  cancellation = true; await f.engine.checkPending({ number: 104n }); assert.equal(f.journal.pending, null);
});
