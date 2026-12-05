export const BPS = 10_000n;
export const ceilDiv = (a, b) => { if (b <= 0n || a < 0n) throw new Error('Invalid division'); return (a + b - 1n) / b; };
export function v2Out(amount, reserveIn, reserveOut, feeBps) {
  if (amount <= 0n || reserveIn <= 0n || reserveOut <= 0n || feeBps < 0n || feeBps >= BPS) throw new Error('Invalid pool quote');
  const input = amount * (BPS - feeBps);
  return input * reserveOut / (reserveIn * BPS + input);
}
export function v2In(output, reserveIn, reserveOut, feeBps) {
  if (output <= 0n || output >= reserveOut || reserveIn <= 0n || feeBps < 0n || feeBps >= BPS) throw new Error('Insufficient pool liquidity');
  return reserveIn * output * BPS / ((reserveOut - output) * (BPS - feeBps)) + 1n;
}
/// Mirrors the executor: the operator takes 10% of gross profit (after the lender fee) and the
/// reimbursed cost comes out of the user's 90% only. `net` is the user's signed result, so a trade the
/// executor would refuse (net <= 0) pays nobody.
export function splitProfit(gross, cost) {
  const operator = gross > 0n ? gross / 10n : 0n, net = gross - operator - cost;
  if (net <= 0n) return { user: 0n, operator: 0n, net };
  return { user: net, operator, net };
}
export function passesProfit(gross, cost, minimum, builderCost, maxBuilderTipBps) {
  const { user } = splitProfit(gross, cost);
  return user > 0n && user >= minimum && builderCost * BPS <= gross * BigInt(maxBuilderTipBps);
}

/// Bounded integer search: geometric samples followed by local interval refinement.
/// V4 hooks may make the objective discontinuous; this selects the best sample, not a global proof.
export async function optimizeSize(evaluate, min, max, { samples = 12, refinements = 10 } = {}) {
  if (min <= 0n || max < min || samples < 2 || refinements < 0) throw new Error('Invalid size bounds');
  const points = new Set([min.toString(), max.toString()]);
  for (let i = 1; i < samples; i++) {
    points.add((min + (max - min) * BigInt(i * i) / BigInt(samples * samples)).toString());
  }
  const cache = new Map(); let best = null;
  async function visit(amount) {
    const key = amount.toString();
    if (cache.has(key)) return cache.get(key);
    let result = null;
    try { result = await evaluate(amount); } catch { /* A failed on-chain quote excludes only this sample. */ }
    if (result && typeof result.score !== 'bigint') throw new Error('Optimizer requires integer scores');
    cache.set(key, result);
    if (result && (!best || result.score > best.score)) best = { ...result, amount };
    return result;
  }
  const sorted = [...points].map(BigInt).sort((a, b) => a < b ? -1 : a > b ? 1 : 0);
  for (const amount of sorted) await visit(amount);
  if (!best) return null;
  const index = sorted.indexOf(best.amount);
  let low = sorted[Math.max(0, index - 1)], high = sorted[Math.min(sorted.length - 1, index + 1)];
  for (let i = 0; i < refinements && high - low > 2n; i++) {
    const left = low + (high - low) / 3n, right = high - (high - low) / 3n;
    const l = await visit(left), r = await visit(right);
    if (r && (!l || r.score > l.score)) low = left; else high = right;
  }
  await visit(low); await visit(high);
  return best;
}
