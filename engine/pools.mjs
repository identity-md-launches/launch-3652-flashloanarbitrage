import { ZeroAddress } from './vendor/ethers.js';
import { arb, coder, poolKeyType, tokenAbi, v2Abi, v3PoolAbi, v3Quoter, v4Quoter, factoryAbi, routerAbi } from './abi.mjs';
import { BPS, ceilDiv, v2In, v2Out } from './math.mjs';

const lower = value => value.toLowerCase();
export const venueId = type => ({ v2: 0, v3: 1, v4: 2 })[type];

export function enumerateRoutes(config) {
  const routes = [], tokens = new Map(config.tokens.map(t => [t.address, t]));
  function walk(token, path, seenTokens, seenPools) {
    if (path.length >= 4 || routes.length >= config.maxRoutes) return;
    for (const pool of config.pools) {
      if (seenPools.has(pool.id) || ![pool.token0, pool.token1].includes(token)) continue;
      const next = token === pool.token0 ? pool.token1 : pool.token0;
      const step = { pool, tokenIn: token, tokenOut: next };
      const candidate = [...path, step];
      if (next === config.loanToken) {
        const specialized = candidate.some(s => !tokens.get(s.tokenIn).blueChip || !tokens.get(s.tokenOut).blueChip
          || ['new-launch', 'new-venue', 'liquidation-dislocation'].includes(s.pool.category)
          || (s.pool.type === 'v4' && s.pool.key.hooks !== ZeroAddress));
        if (candidate.length >= 2 && specialized && routes.length < config.maxRoutes) routes.push(candidate);
      } else if (!seenTokens.has(next)) {
        walk(next, candidate, new Set([...seenTokens, next]), new Set([...seenPools, pool.id]));
      }
    }
  }
  walk(config.loanToken, [], new Set([config.loanToken]), new Set());
  return routes;
}

export class PoolReader {
  constructor(rpc, config) { this.rpc = rpc; this.config = config; }
  async verify(block) {
    const c = this.config;
    for (const token of c.tokens) {
      const [decimals] = await this.rpc.call(token.address, tokenAbi, 'decimals', [], block);
      if (Number(decimals) !== token.decimals) throw new Error(`Decimals mismatch: ${token.address}`);
    }
    for (const p of c.pools) {
      const [allowed] = await this.rpc.call(c.executor, arb, 'venues', [venueId(p.type), p.target], block);
      if (!allowed) throw new Error(`Venue not enabled: ${p.id}`);
      const dependencies = p.type === 'v4' ? [p.target, p.quoter] : [p.address, p.target, ...(p.quoter ? [p.quoter] : [])];
      for (const target of dependencies) {
        if (await this.rpc.request('eth_getCode', [target, block]) === '0x') throw new Error(`Missing dependency code: ${p.id}`);
      }
      if (p.type !== 'v4') {
        const iface = p.type === 'v2' ? v2Abi : v3PoolAbi;
        const [t0] = await this.rpc.call(p.address, iface, 'token0', [], block);
        const [t1] = await this.rpc.call(p.address, iface, 'token1', [], block);
        if (lower(t0) !== p.token0 || lower(t1) !== p.token1) throw new Error(`Pool token mismatch: ${p.id}`);
        const [factory] = await this.rpc.call(p.target, routerAbi, 'factory', [], block);
        const [registered] = await this.rpc.call(factory, factoryAbi, p.type === 'v2' ? 'getPair' : 'getPool',
          p.type === 'v2' ? [p.token0, p.token1] : [p.token0, p.token1, p.fee], block);
        if (lower(registered) !== p.address) throw new Error(`Router does not use pool: ${p.id}`);
        if (p.type === 'v3') {
          const [fee] = await this.rpc.call(p.address, iface, 'fee', [], block);
          if (Number(fee) !== p.fee) throw new Error(`Fee mismatch: ${p.id}`);
        }
      } else if (p.key.hooks !== ZeroAddress) {
        const [allowedHook] = await this.rpc.call(c.executor, arb, 'hooks', [p.key.hooks], block);
        if (!allowedHook) throw new Error(`Unreviewed hook: ${p.id}`);
      }
    }
  }

  async snapshot(block) {
    const reserves = new Map(), quotes = new Map();
    for (const p of this.config.pools) {
      if (p.type === 'v2') {
        const [r0, r1] = await this.rpc.call(p.address, v2Abi, 'getReserves', [], block);
        reserves.set(p.id, [r0, r1]);
      } else if (p.type === 'v3') {
        await this.rpc.call(p.address, v3PoolAbi, 'slot0', [], block);
        await this.rpc.call(p.address, v3PoolAbi, 'liquidity', [], block);
      }
    }
    return { block, reserves, quotes };
  }

  async quote(step, amount, snapshot, exactOutput = false) {
    if (amount <= 0n) throw new Error('Nonpositive quote');
    const p = step.pool, zeroForOne = step.tokenIn === p.token0;
    const cacheKey = `${p.id}:${zeroForOne}:${exactOutput}:${amount}`;
    if (snapshot.quotes.has(cacheKey)) return snapshot.quotes.get(cacheKey);
    let result;
    if (p.type === 'v2') {
      const reserves = snapshot.reserves.get(p.id);
      const [ri, ro] = zeroForOne ? reserves : [reserves[1], reserves[0]];
      result = (exactOutput ? v2In : v2Out)(amount, ri, ro, BigInt(p.feeBps));
    } else {
      const method = exactOutput ? 'quoteExactOutputSingle' : 'quoteExactInputSingle';
      const params = p.type === 'v3' ? [step.tokenIn, step.tokenOut, amount, p.fee, 0n]
        : [p.key, zeroForOne, amount, p.hookData];
      [result] = await this.rpc.call(p.quoter, p.type === 'v3' ? v3Quoter : v4Quoter, method, [params], snapshot.block);
    }
    if (result <= 0n) throw new Error('Empty quote');
    snapshot.quotes.set(cacheKey, result);
    return result;
  }

  async route(route, amount, snapshot) {
    const legs = [];
    for (const step of route) {
      amount = await this.quote(step, amount, snapshot);
      const minAmountOut = amount * (BPS - BigInt(this.config.slippageBps)) / BPS;
      if (minAmountOut === 0n) throw new Error('Dust quote');
      const p = step.pool;
      legs.push({ venue: venueId(p.type), target: p.target, tokenIn: step.tokenIn, tokenOut: step.tokenOut, minAmountOut,
        data: p.type === 'v2' ? '0x' : p.type === 'v3' ? coder.encode(['uint24'], [p.fee]) : coder.encode([poolKeyType, 'bytes'], [p.key, p.hookData]) });
    }
    return { amountOut: amount, legs };
  }

  async nativeCost(nativeAmount, snapshot) {
    if (nativeAmount === 0n) return 0n;
    if (this.config.loanToken === this.config.wrappedNative) return nativeAmount;
    let from = this.config.loanToken;
    const path = this.config.costPath.map(step => {
      const result = { pool: this.config.pools.find(p => p.id === step.pool), tokenIn: from, tokenOut: step.tokenOut };
      from = step.tokenOut; return result;
    });
    let cost = nativeAmount;
    for (const step of path.reverse()) cost = await this.quote(step, cost, snapshot, true);
    return ceilDiv(cost * (BPS + BigInt(this.config.costSafetyBps)), BPS);
  }
}
