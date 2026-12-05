import { validateConfig } from '../config.mjs';
import { arb } from '../abi.mjs';
import { splitProfit } from '../math.mjs';
import { hex } from '../rpc.mjs';

// Synthetic addresses exclusively for offline tests, never deployment defaults.
export const addr = n => `0x${n.toString(16).padStart(40, '0')}`;
export function rawConfig() {
  return {
    chainId: '1', readRpc: 'http://localhost:8545', executor: addr(100), user: addr(101), sender: addr(102),
    loanToken: addr(1), wrappedNative: addr(1), minAmount: '1000000000000000000', maxAmount: '100000000000000000000',
    minNetProfit: '1000000000000000', maxCost: '1000000000000000000', maxGasPriceWei: '100000000000', priorityFeeWei: '1000000000',
    samples: 3, refinements: 1, stateDirectory: 'test/scratch/engine-state',
    tokens: [{ address: addr(1), decimals: 18, blueChip: true }, { address: addr(2), decimals: 6, blueChip: false }],
    pools: [
      { id: 'one', type: 'v2', address: addr(10), target: addr(20), token0: addr(1), token1: addr(2), feeBps: 30, category: 'long-tail' },
      { id: 'two', type: 'v2', address: addr(11), target: addr(21), token0: addr(1), token1: addr(2), feeBps: 30, category: 'long-tail' },
    ], costPath: [],
  };
}
export const config = () => validateConfig(rawConfig());
export class MemoryJournal {
  pending = null; entries = []; saves = [];
  async init() {}
  async close() {}
  async save(value) { this.pending = value; this.saves.push(value); }
  async record(value) { this.entries.push(value); }
}
export class FakeRpc {
  constructor(c = config()) {
    this.c = c; this.calls = []; this.estimates = []; this.simulations = [];
    this.head = { number: '0x64', hash: `0x${'ab'.repeat(32)}`, timestamp: '0x2710', baseFeePerGas: hex(10n ** 9n) };
    this.paused = false; this.disabled = false; this.receipt = null; this.nonce = 0n; this.rejectLenders = new Set(); this.failCalls = false;
  }
  async call(to, _abi, method, args, block) {
    this.calls.push({ to, method, args, block });
    if (method === 'paused') return [this.paused];
    if (method === 'rules') return { executor: this.c.sender, minNetProfit: this.c.minNetProfit,
      maxAmount: this.c.maxAmount, maxCost: this.c.maxCost, maxGasPrice: this.c.maxGasPriceWei, enabled: !this.disabled };
    if (method === 'nonces') return [4n];
    if (method === 'lenders') return [addr(200 + args[0])];
    if (method === 'balanceOf') return [10n ** 25n];
    if (method === 'FLASHLOAN_PREMIUM_TOTAL') return [5n];
    if (method === 'getProtocolFeesCollector') return [addr(210)];
    if (method === 'getFlashLoanFeePercentage') return [0n];
    throw new Error(`Unexpected call ${method}`);
  }
  async request(method, params = []) {
    this.calls.push({ method, params });
    if (method === 'eth_chainId') return hex(this.c.chainId);
    if (method === 'eth_getCode') return '0x6000';
    if (method === 'eth_getBlockByNumber') return { ...this.head };
    if (method === 'eth_getBalance') return hex(10n ** 24n);
    if (method === 'eth_getTransactionCount') return hex(this.nonce);
    if (method === 'eth_getTransactionReceipt') return this.receipt;
    if (method === 'eth_estimateGas' || method === 'eth_call') {
      const [tx, block] = params;
      if (this.failCalls) throw new Error('node unavailable');
      const [trade] = arb.decodeFunctionData('executeArbitrage', tx.data);
      if (this.rejectLenders.has(Number(trade.lender))) throw new Error('lender unavailable');
      const profit = splitProfit(trade.amount / 10n - trade.maxLoanFee, trade.cost).user;
      if (profit < trade.minNetProfit) throw new Error('InsufficientProfit');
      if (method === 'eth_estimateGas') { this.estimates.push({ tx, block, trade }); return hex(300000n); }
      this.simulations.push({ tx: { ...tx }, block, trade });
      return arb.encodeFunctionResult('executeArbitrage', [profit]);
    }
    throw new Error(`Unexpected request ${method}`);
  }
}
export class FakePools {
  constructor(c = config()) { this.c = c; }
  async verify() {}
  async snapshot(block) { return { block }; }
  async nativeCost(amount) { return amount; }
  async route(route, amount) {
    return { amountOut: amount + amount / 10n, legs: route.map(step => ({ venue: 0, target: step.pool.target,
      tokenIn: step.tokenIn, tokenOut: step.tokenOut, minAmountOut: 1n, data: '0x' })) };
  }
}
