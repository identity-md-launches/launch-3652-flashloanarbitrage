import { EventEmitter } from 'node:events';
import { setTimeout as delay } from 'node:timers/promises';
import { Transaction, ZeroAddress } from './vendor/ethers.js';
import { arb, lenderAbi, tokenAbi } from './abi.mjs';
import { hex } from './rpc.mjs';
import { BPS, ceilDiv, optimizeSize, splitProfit, passesProfit } from './math.mjs';
import { enumerateRoutes } from './pools.mjs';

const min = (a, b) => a < b ? a : b;
const max = (a, b) => a > b ? a : b;
const lower = value => value.toLowerCase();

export class Engine extends EventEmitter {
  constructor({ config, rpc, pools, journal, signer = null, relay = null, live = false }) {
    super();
    this.config = config; this.rpc = rpc; this.pools = pools; this.journal = journal;
    this.signer = signer; this.relay = relay; this.live = live;
    this.head = null; this.generation = 0; this.running = false; this.runningScan = null;
    this.lastScan = null; this.opportunities = []; this.status = 'stopped'; this.log = []; this.abort = null;
    this.routes = enumerateRoutes(config);
    if (live && (!signer || !relay)) throw new Error('Live mode requires a signer and private relay');
    if (signer && lower(signer.address) !== config.sender) throw new Error('Signer does not match configured sender');
  }

  state() {
    return { status: this.status, live: this.live, chainId: this.config.chainId, head: this.head,
      opportunities: this.opportunities, pending: this.journal.pending, trades: this.log };
  }
  publish() { this.emit('state', this.state()); }
  async record(event) {
    await this.journal.record(event); this.log.push(event); if (this.log.length > 100) this.log.shift(); this.publish();
  }
  current(generation) { return generation === this.generation && this.running; }
  async init() {
    const chain = BigInt(await this.rpc.request('eth_chainId'));
    if (chain !== this.config.chainId) throw new Error('RPC chain does not match configuration');
    if (this.live && chain !== 1n) throw new Error('Private relay is supported on Ethereum mainnet only; add a chain-specific private transport before live execution elsewhere');
    if (await this.rpc.request('eth_getCode', [this.config.executor, 'latest']) === '0x') throw new Error('Executor is not deployed');
    if (!this.routes.length) throw new Error('No eligible 2..4-leg routes; contested blue-chip cycles are excluded');
    await this.pools.verify('latest');
    await this.journal.init();
    this.status = this.live ? 'ready' : 'dry-run'; this.publish();
  }

  async start() {
    if (this.running) throw new Error('Engine already started');
    await this.init(); this.running = true; this.abort = new AbortController();
    try {
      while (this.running) {
        try { await this.tick(); }
        catch (error) { this.status = 'rpc-error'; this.opportunities = []; this.generation++; this.emit('diagnostic', error.message); this.publish(); }
        try { await delay(this.config.pollMs, undefined, { signal: this.abort.signal }); }
        catch (error) { if (error.name !== 'AbortError') throw error; }
      }
      await this.runningScan;
    } finally { await this.journal.close(); this.status = 'stopped'; this.publish(); }
  }

  stop() { this.running = false; this.generation++; this.opportunities = []; this.abort?.abort(); this.publish(); }

  async once() {
    if (this.live) throw new Error('Live mode requires continuous receipt monitoring');
    await this.init(); this.running = true;
    try { await this.tick(); await this.runningScan; return this.state(); }
    finally { this.stop(); await this.journal.close(); }
  }

  async tick() {
    const block = await this.rpc.request('eth_getBlockByNumber', ['latest', false]);
    if (!block || !block.hash || !block.number || block.baseFeePerGas === undefined) throw new Error('Incomplete block');
    if (this.head?.hash !== block.hash) {
      this.head = { number: BigInt(block.number), hash: block.hash, timestamp: BigInt(block.timestamp), baseFee: BigInt(block.baseFeePerGas) };
      this.generation++;
      // Clear immediately on EVERY new block/hash, even if the previous scan is still awaiting RPC.
      this.opportunities = []; this.status = 'scanning'; this.publish();
    }
    if (!this.runningScan && this.lastScan !== this.head.hash) {
      const head = { ...this.head }, generation = this.generation;
      this.lastScan = head.hash;
      this.runningScan = this.scan(head, generation).catch(error => {
        if (this.current(generation)) { this.status = 'scan-error'; this.opportunities = []; this.emit('diagnostic', error.message); this.publish(); }
      }).finally(() => { this.runningScan = null; });
    }
  }

  async readRules(block) {
    const c = this.config;
    const [paused] = await this.rpc.call(c.executor, arb, 'paused', [], block);
    const r = await this.rpc.call(c.executor, arb, 'rules', [c.user, c.loanToken], block);
    if (paused || !r.enabled || (lower(r.executor) !== c.sender && c.user !== c.sender)) return null;
    const [nonce] = await this.rpc.call(c.executor, arb, 'nonces', [c.user], block);
    return { minimum: max(c.minNetProfit, r.minNetProfit), maxAmount: min(c.maxAmount, r.maxAmount),
      maxCost: min(c.maxCost, r.maxCost), maxGasPrice: min(c.maxGasPriceWei, r.maxGasPrice), nonce };
  }

  async scan(head, generation) {
    if (this.journal.pending) {
      await this.checkPending(head);
      if (this.journal.pending) { this.status = 'pending'; this.publish(); return; }
    }
    const block = hex(head.number), rule = await this.readRules(block);
    if (!rule || rule.maxAmount < this.config.minAmount) { this.status = 'awaiting-user-rules'; this.publish(); return; }
    const maxFee = head.baseFee * 2n + this.config.priorityFeeWei;
    if (maxFee > rule.maxGasPrice) { this.status = 'gas-cap'; this.publish(); return; }
    const snapshot = await this.pools.snapshot(block);
    const lenders = await this.lendersAt(block);
    const candidates = [];
    for (const route of this.routes) {
      if (!this.current(generation)) return;
      const gasHint = 250_000n + BigInt(route.length) * 110_000n;
      const cost = await this.pools.nativeCost(gasHint * maxFee, snapshot);
      const optimum = await optimizeSize(async amount => {
        if (!this.current(generation)) throw new Error('Stale scan');
        const quote = await this.pools.route(route, amount, snapshot);
        const available = lenders.find(l => l.liquidity === null || l.liquidity >= amount);
        if (!available) return null;
        const gross = quote.amountOut - amount - available.fee(amount);
        return { score: splitProfit(gross, cost).net, quote };
      }, this.config.minAmount, rule.maxAmount, this.config);
      if (optimum?.score >= rule.minimum) candidates.push({ route, ...optimum });
    }
    candidates.sort((a, b) => a.score > b.score ? -1 : a.score < b.score ? 1 : 0);
    for (const candidate of candidates) {
      if (!this.current(generation)) return;
      // Ordered fallback is based on full-transaction simulation, not a hardcoded fee promise.
      for (const lender of lenders) {
        if (lender.liquidity !== null && lender.liquidity < candidate.amount) continue;
        let prepared;
        try { prepared = await this.prepare(candidate, lender, rule, snapshot, head, maxFee); }
        catch (error) { this.emit('diagnostic', `Candidate rejected on lender ${lender.kind}: ${error.message}`); continue; }
        if (!this.current(generation)) return;
        const publicOpportunity = { route: candidate.route.map(s => s.pool.id), amount: candidate.amount,
          lender: lender.kind, simulatedUserProfit: prepared.userProfit, cost: prepared.trade.cost,
          gasLimit: prepared.gasLimit, observedBlock: head.number, expiresAtBlock: prepared.trade.validUntilBlock };
        this.opportunities.push(publicOpportunity); this.publish();
        if (this.live) { await this.submit(prepared, head, generation); return; }
        break;
      }
    }
    if (this.current(generation)) { this.status = this.live ? 'watching' : 'dry-run'; this.publish(); }
  }

  async lendersAt(block) {
    const result = [];
    for (let kind = 0; kind < 3; kind++) {
      const [target] = await this.rpc.call(this.config.executor, arb, 'lenders', [kind], block);
      if (target === ZeroAddress) continue;
      try {
        let liquidity = null, rate = 0n;
        if (kind < 2) [liquidity] = await this.rpc.call(this.config.loanToken, tokenAbi, 'balanceOf', [target], block);
        if (kind === 2) [rate] = await this.rpc.call(target, lenderAbi, 'FLASHLOAN_PREMIUM_TOTAL', [], block);
        if (kind === 1) {
          const [collector] = await this.rpc.call(target, lenderAbi, 'getProtocolFeesCollector', [], block);
          [rate] = await this.rpc.call(collector, lenderAbi, 'getFlashLoanFeePercentage', [], block);
        }
        // Fees are upper bounds for maxLoanFee, so both are rounded up: Balancer rounds up, and the Aave V3
        // pool charges up to ceil(amount * premium / 10000) (older releases rounded half-up, never above it).
        result.push({ kind, target, liquidity, fee: amount => kind === 0 ? 0n : kind === 1 ? ceilDiv(amount * rate, 10n ** 18n) : ceilDiv(amount * rate, BPS) });
      } catch { this.emit('diagnostic', `Lender ${kind} is unavailable at block ${block}`); }
    }
    return result;
  }

  async prepare(candidate, lender, rule, snapshot, head, maxFee) {
    const c = this.config, fee = lender.fee(candidate.amount);
    const gross = candidate.quote.amountOut - candidate.amount - fee;
    const initialGas = min(c.maxGas, 250_000n + BigInt(candidate.route.length) * 110_000n);
    const trade = { user: c.user, loanToken: c.loanToken, lender: lender.kind, amount: candidate.amount,
      maxLoanFee: fee, minNetProfit: rule.minimum, cost: await this.pools.nativeCost(initialGas * maxFee, snapshot),
      deadline: head.timestamp + 36n, validUntilBlock: head.number + 1n, nonce: rule.nonce, legs: candidate.quote.legs };
    if (trade.cost > rule.maxCost || !passesProfit(gross, trade.cost, rule.minimum, 0n, c.maxBuilderTipBps)) throw new Error('Unprofitable quote or cost cap');
    const tx = { from: c.sender, to: c.executor, value: '0x0', data: arb.encodeFunctionData('executeArbitrage', [trade]), gas: hex(c.maxGas), gasPrice: hex(maxFee) };
    // eth_estimateGas must execute the complete atomic flash loan, including the profit guard.
    const estimate = BigInt(await this.rpc.request('eth_estimateGas', [tx, snapshot.block]));
    const gasLimit = ceilDiv(estimate * (BPS + BigInt(c.gasPaddingBps)), BPS);
    if (gasLimit > c.maxGas) throw new Error('Gas limit cap');
    // Reimbursement is what the sender can actually be charged: the trade is valid for the next block only,
    // whose base fee is at most 9/8 of this one, and execution uses about the estimate. The padded limit at
    // maxFeePerGas stays the go/no-go bound and the sender balance check, but is never paid out.
    const worstCost = await this.pools.nativeCost(gasLimit * maxFee, snapshot);
    trade.cost = min(worstCost, await this.pools.nativeCost(estimate * (ceilDiv(head.baseFee * 9n, 8n) + c.priorityFeeWei), snapshot));
    const builderCost = await this.pools.nativeCost(gasLimit * c.priorityFeeWei, snapshot);
    if (worstCost > rule.maxCost || !passesProfit(gross, worstCost, rule.minimum, builderCost, c.maxBuilderTipBps)) throw new Error('Net threshold or builder-tip cap');
    tx.data = arb.encodeFunctionData('executeArbitrage', [trade]); tx.gas = hex(gasLimit);
    // Exact final calldata, sender, value, gas ceiling and conservative gas price are simulated.
    const raw = await this.rpc.request('eth_call', [tx, snapshot.block]);
    const [userProfit] = arb.decodeFunctionResult('executeArbitrage', raw);
    if (userProfit < rule.minimum || builderCost * BPS > (userProfit + trade.cost) * BigInt(c.maxBuilderTipBps)) throw new Error('Simulation below minimum or tip cap');
    return { trade, tx, gasLimit, maxFee, userProfit };
  }

  async submit(prepared, head, generation) {
    if (!this.current(generation) || this.journal.pending) return;
    const latest = await this.rpc.request('eth_getBlockByNumber', ['latest', false]);
    if (latest.hash !== head.hash) return;
    const c = this.config;
    const [confirmedNonce, pendingNonce, balance] = await Promise.all([
      this.rpc.request('eth_getTransactionCount', [c.sender, 'latest']),
      this.rpc.request('eth_getTransactionCount', [c.sender, 'pending']),
      this.rpc.request('eth_getBalance', [c.sender, 'latest']),
    ]);
    if (BigInt(confirmedNonce) !== BigInt(pendingNonce)) throw new Error('Sender has another pending transaction');
    if (BigInt(balance) < prepared.gasLimit * prepared.maxFee) throw new Error('Sender needs ETH for gas');
    const unsigned = { type: 2, chainId: c.chainId, nonce: Number(BigInt(confirmedNonce)), to: c.executor,
      value: 0n, data: prepared.tx.data, gasLimit: prepared.gasLimit,
      maxFeePerGas: prepared.maxFee, maxPriorityFeePerGas: c.priorityFeeWei };
    if (!Number.isSafeInteger(unsigned.nonce)) throw new Error('Unsafe transaction nonce');
    const raw = await this.signer.signTransaction(unsigned);
    const signed = Transaction.from(raw);
    if (signed.unsignedHash !== Transaction.from(unsigned).unsignedHash || lower(signed.from) !== c.sender) throw new Error('Signer returned a different transaction');
    if (!this.current(generation)) return;
    // Recheck both the block and exact signed transaction after a potentially slow external signer.
    const last = await this.rpc.request('eth_getBlockByNumber', ['latest', false]);
    if (last.hash !== head.hash) return;
    await this.rpc.request('eth_call', [prepared.tx, hex(head.number)]);
    if (!this.current(generation)) return;
    const pending = { hash: signed.hash, nonce: unsigned.nonce, validUntilBlock: prepared.trade.validUntilBlock.toString(),
      observedBlock: head.number.toString(), status: 'submission-uncertain' };
    // Durable before network I/O. Timeout cannot cause a second trade or nonce reuse.
    await this.journal.save(pending);
    try {
      const result = await this.relay.send(raw, prepared.trade.validUntilBlock);
      if (lower(result) !== lower(signed.hash)) throw new Error('Relay returned unexpected transaction hash');
      await this.journal.save({ ...pending, status: 'submitted' });
      await this.record({ type: 'submitted', hash: signed.hash, nonce: unsigned.nonce });
    } catch {
      await this.record({ type: 'submission-uncertain', hash: signed.hash, nonce: unsigned.nonce });
    }
    this.status = 'pending'; this.opportunities = []; this.publish();
  }

  async checkPending(head) {
    const pending = this.journal.pending;
    if (!pending) return;
    const receipt = await this.rpc.request('eth_getTransactionReceipt', [pending.hash]);
    if (receipt) {
      const canonical = await this.rpc.request('eth_getBlockByNumber', [receipt.blockNumber, false]);
      if (canonical?.hash !== receipt.blockHash) return;
      if (head.number < BigInt(receipt.blockNumber) + BigInt(this.config.confirmations - 1)) return;
      const trades = (receipt.logs ?? []).filter(log => lower(log.address) === this.config.executor).flatMap(log => {
        try { const parsed = arb.parseLog(log); return parsed?.name === 'ArbitrageExecuted' ? [{ user: parsed.args.user,
          userProfit: parsed.args.userProfit, operatorProfit: parsed.args.operatorProfit, cost: parsed.args.cost }] : []; } catch { return []; }
      });
      await this.record({ type: BigInt(receipt.status) === 1n ? 'confirmed' : 'reverted', hash: pending.hash, block: receipt.blockNumber, trades });
      await this.journal.save(null); return;
    }
    if (head.number <= BigInt(pending.validUntilBlock) + BigInt(this.config.confirmations)) return;
    const nonce = BigInt(await this.rpc.request('eth_getTransactionCount', [this.config.sender, 'latest']));
    if (nonce > BigInt(pending.nonce)) {
      await this.record({ type: 'nonce-consumed-without-receipt', hash: pending.hash });
      // Unknown sender activity is not treated as a successful arbitrage. Keep the slot blocked.
      this.status = 'operator-attention'; return;
    }
    if (!this.live || !this.relay) { this.status = 'pending-needs-private-cancellation'; return; }
    const cancelled = await this.relay.cancel(pending.hash);
    if (cancelled !== true) { this.status = 'pending-needs-private-cancellation'; return; }
    await this.record({ type: 'expired-and-cancelled', hash: pending.hash });
    await this.journal.save(null);
  }
}
