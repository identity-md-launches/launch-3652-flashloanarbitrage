import { getAddress, ZeroAddress } from './vendor/ethers.js';

export function address(value, label) {
  if (typeof value !== 'string') throw new Error(`${label} must be configured`);
  const result = getAddress(value);
  if (result === ZeroAddress) throw new Error(`${label} cannot be zero`);
  return result.toLowerCase();
}
function integer(value, label, minimum = 0n) {
  if (typeof value !== 'string' || !/^\d+$/.test(value) || BigInt(value) < minimum) throw new Error(`${label} must be a decimal integer string >= ${minimum}`);
  return BigInt(value);
}
function bounded(value, fallback, min, max, label) {
  value ??= fallback;
  if (!Number.isSafeInteger(value) || value < min || value > max) throw new Error(`Invalid ${label}`);
  return value;
}

export function validateConfig(raw) {
  const c = structuredClone(raw);
  c.chainId = integer(c.chainId, 'chainId', 1n);
  // New chain deployments require an explicit configuration. No addresses are reused implicitly.
  for (const field of ['executor', 'user', 'sender', 'loanToken', 'wrappedNative']) c[field] = address(c[field], field);
  if (c.user === c.executor || c.sender === c.executor) throw new Error('Invalid user or sender');
  const rpc = new URL(c.readRpc);
  if (!['https:', 'http:'].includes(rpc.protocol) || rpc.username || rpc.password) throw new Error('Invalid readRpc');
  for (const field of ['minAmount', 'maxAmount', 'minNetProfit', 'maxGasPriceWei', 'priorityFeeWei']) c[field] = integer(c[field], field, 1n);
  c.maxCost = integer(c.maxCost, 'maxCost');
  if (c.minAmount > c.maxAmount || c.priorityFeeWei > c.maxGasPriceWei) throw new Error('Inverted bounds');
  c.slippageBps = bounded(c.slippageBps, 30, 1, 500, 'slippageBps');
  c.costSafetyBps = bounded(c.costSafetyBps, 1000, 0, 5000, 'costSafetyBps');
  c.maxBuilderTipBps = bounded(c.maxBuilderTipBps, 2000, 0, 8999, 'maxBuilderTipBps');
  c.pollMs = bounded(c.pollMs, 1000, 50, 30_000, 'pollMs');
  c.maxRoutes = bounded(c.maxRoutes, 24, 1, 256, 'maxRoutes');
  c.samples = bounded(c.samples, 12, 2, 32, 'samples');
  c.refinements = bounded(c.refinements, 10, 0, 24, 'refinements');
  c.maxGas = BigInt(bounded(c.maxGas, 1_500_000, 100_000, 10_000_000, 'maxGas'));
  c.gasPaddingBps = bounded(c.gasPaddingBps, 2500, 1000, 10_000, 'gasPaddingBps');
  c.confirmations = bounded(c.confirmations, 2, 1, 64, 'confirmations');
  c.statusPort = bounded(c.statusPort, 8787, 1024, 65535, 'statusPort');
  if (typeof c.stateDirectory !== 'string' || !c.stateDirectory) throw new Error('stateDirectory is required');
  if (!Array.isArray(c.tokens) || !c.tokens.length) throw new Error('Reviewed tokens are required');
  c.tokens = c.tokens.map(t => {
    if (typeof t.blueChip !== 'boolean') throw new Error('Explicit blueChip classification is required for every token');
    return { ...t, address: address(t.address, 'token'), decimals: bounded(t.decimals, undefined, 0, 36, 'token decimals') };
  });
  const tokens = new Set(c.tokens.map(t => t.address));
  if (tokens.size !== c.tokens.length || !tokens.has(c.loanToken) || !tokens.has(c.wrappedNative)) throw new Error('Duplicate or missing token');
  if (c.tokens.find(t => t.address === c.wrappedNative).decimals !== 18) throw new Error('Wrapped native currency must have 18 decimals');
  if (!Array.isArray(c.pools) || !c.pools.length || c.pools.length > 256) throw new Error('Configure 1..256 reviewed pools');
  const poolIds = new Set(), physicalPools = new Set();
  c.pools = c.pools.map(p => {
    if (typeof p.id !== 'string' || !p.id || poolIds.has(p.id)) throw new Error('Pool IDs must be unique');
    poolIds.add(p.id);
    if (!['v2', 'v3', 'v4'].includes(p.type)) throw new Error('Unsupported venue type');
    if (!['long-tail', 'new-launch', 'new-venue', 'hook', 'liquidation-dislocation', 'blue-chip'].includes(p.category)) throw new Error('Pool strategy category required');
    p.token0 = address(p.token0, 'pool token0'); p.token1 = address(p.token1, 'pool token1');
    if (p.token0 >= p.token1 || !tokens.has(p.token0) || !tokens.has(p.token1)) throw new Error('Pool tokens must be sorted and reviewed');
    p.target = address(p.target, 'pool target');
    if (p.type !== 'v4') p.address = address(p.address, 'pool address');
    if (p.type === 'v2') p.feeBps = bounded(p.feeBps, undefined, 0, 1000, 'v2 fee');
    if (p.type !== 'v2') p.quoter = address(p.quoter, 'quoter');
    if (p.type === 'v3') p.fee = bounded(p.fee, undefined, 1, 1_000_000, 'v3 fee');
    if (p.type === 'v4') {
      if (!p.key) throw new Error('v4 pool key required');
      p.key.currency0 = address(p.key.currency0, 'currency0'); p.key.currency1 = address(p.key.currency1, 'currency1');
      if (p.key.currency0 !== p.token0 || p.key.currency1 !== p.token1) throw new Error('v4 key mismatch');
      p.key.fee = bounded(p.key.fee, undefined, 0, 0xffffff, 'v4 fee');
      p.key.tickSpacing = bounded(p.key.tickSpacing, undefined, 1, 32767, 'tick spacing');
      // Zero here is a protocol-defined no-hook currency pool, never a missing deployment value.
      p.key.hooks = getAddress(p.key.hooks).toLowerCase();
      if (typeof p.hookData !== 'string' || !/^0x(?:[0-9a-fA-F]{2})*$/.test(p.hookData)) throw new Error('Invalid hook data');
    }
    const identity = p.type === 'v4' ? `${p.target}:${p.token0}:${p.token1}:${p.key.fee}:${p.key.tickSpacing}:${p.key.hooks}` : p.address;
    if (physicalPools.has(identity)) throw new Error('Duplicate underlying pool');
    physicalPools.add(identity);
    return p;
  });
  c.costPath ??= [];
  if (!Array.isArray(c.costPath) || c.costPath.length > 4) throw new Error('Invalid cost path');
  let token = c.loanToken;
  for (const step of c.costPath) {
    const pool = c.pools.find(p => p.id === step.pool);
    step.tokenOut = address(step.tokenOut, 'costPath tokenOut');
    if (!pool || ![pool.token0, pool.token1].includes(token) || ![pool.token0, pool.token1].includes(step.tokenOut) || token === step.tokenOut) throw new Error('Disconnected cost path');
    token = step.tokenOut;
  }
  if (token !== c.wrappedNative || (c.loanToken === c.wrappedNative && c.costPath.length)) throw new Error('Cost path must buy wrapped native currency using the loan token');
  return c;
}
