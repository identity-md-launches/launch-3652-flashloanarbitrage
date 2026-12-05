import { spawn } from 'node:child_process';
import { createServer } from 'node:net';
import { readFile, mkdir, mkdtemp } from 'node:fs/promises';
import { setTimeout as delay } from 'node:timers/promises';
import assert from 'node:assert/strict';
import { ContractFactory, JsonRpcProvider } from '../engine/vendor/ethers.js';
import { Engine } from '../engine/engine.mjs';
import { ReadRpc } from '../engine/rpc.mjs';
import { PoolReader } from '../engine/pools.mjs';
import { Journal } from '../engine/journal.mjs';
import { validateConfig } from '../engine/config.mjs';
import { arb } from '../engine/abi.mjs';

// Local Anvil only. All accounts are disposable test fixtures, never live keys or deployment values.
const reserve = createServer();
await new Promise(resolve => reserve.listen(0, '127.0.0.1', resolve));
const port = reserve.address().port;
await new Promise(resolve => reserve.close(resolve));
const node = spawn('anvil', ['--host', '127.0.0.1', '--port', String(port), '--silent'], { stdio: 'ignore' });
const url = `http://127.0.0.1:${port}`;
let provider, engine;
try {
  for (let i = 0; ; i++) {
    try {
      const response = await fetch(url, { method: 'POST', headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'eth_chainId', params: [] }) });
      assert.equal((await response.json()).result, '0x7a69'); break;
    } catch (error) { if (i >= 99) throw error; await delay(100); }
  }
  provider = new JsonRpcProvider(url, 31337, { cacheTimeout: -1 });
  const owner = await provider.getSigner(0), user = await provider.getSigner(1), sender = await provider.getSigner(2);
  const deploy = async (file, name, args = []) => {
    const artifact = JSON.parse(await readFile(`out/${file}.sol/${name}.json`, 'utf8'));
    const contract = await new ContractFactory(artifact.abi, artifact.bytecode.object, owner).deploy(...args);
    await contract.waitForDeployment(); return contract;
  };
  const mined = async promise => (await promise).wait();
  const weth = await deploy('MockERC20', 'MockERC20', ['WETH', 18]);
  const other = await deploy('MockERC20', 'MockERC20', ['TAIL', 6]);
  const lender = await deploy('MockLender', 'MockLender');
  const first = await deploy('MockCPRouter', 'MockCPRouter', [weth.target, other.target]);
  const second = await deploy('MockCPRouter', 'MockCPRouter', [weth.target, other.target]);
  const executor = await deploy('FlashLoanArbitrage', 'FlashLoanArbitrage', [owner.address]);
  for (const pool of [first, second]) await mined(weth.mint(pool.target, 1000n * 10n ** 18n));
  await mined(other.mint(first.target, 2000000n * 10n ** 6n));
  await mined(other.mint(second.target, 2200000n * 10n ** 6n));
  await mined(first.sync()); await mined(second.sync());
  await mined(weth.mint(lender.target, 1000n * 10n ** 18n));
  await mined(executor.configureLender(0, lender.target));
  await mined(executor.setVenue(0, first.target, true)); await mined(executor.setVenue(0, second.target, true));
  await mined(executor.connect(user).setRules(weth.target, [sender.address, 10n ** 15n, 100n * 10n ** 18n, 10n ** 18n, 100n * 10n ** 9n, true]));
  await mined(executor.connect(user).setRouteToken(other.target, true)); await mined(executor.setPaused(false));
  const [token0, token1] = [weth.target, other.target].sort((a, b) => a.toLowerCase().localeCompare(b.toLowerCase()));
  await mkdir('test/scratch', { recursive: true });
  const stateDirectory = await mkdtemp('test/scratch/e2e-');
  const c = validateConfig({ chainId: '31337', readRpc: url, executor: executor.target, user: user.address, sender: sender.address,
    loanToken: weth.target, wrappedNative: weth.target, minAmount: String(10n ** 18n), maxAmount: String(100n * 10n ** 18n),
    minNetProfit: String(10n ** 15n), maxCost: String(10n ** 18n), maxGasPriceWei: String(100n * 10n ** 9n), priorityFeeWei: String(10n ** 9n),
    stateDirectory, tokens: [{ address: weth.target, decimals: 18, blueChip: true }, { address: other.target, decimals: 6, blueChip: false }],
    pools: [first, second].map((pool, i) => ({ id: `pair-${i}`, type: 'v2', address: pool.target, target: pool.target, token0, token1, feeBps: 30, category: 'long-tail' })), costPath: [] });
  const rpc = new ReadRpc(url);
  let finalTx;
  const original = rpc.request.bind(rpc);
  rpc.request = async (method, params = []) => {
    const result = await original(method, params);
    if (method === 'eth_call' && params[0].data?.startsWith(arb.getFunction('executeArbitrage').selector)) finalTx = params[0];
    return result;
  };
  const journal = new Journal(stateDirectory, { test: 'local-anvil' });
  engine = new Engine({ config: c, rpc, pools: new PoolReader(rpc, c), journal });
  engine.on('diagnostic', message => process.stderr.write(`${message}\n`));
  await engine.init(); engine.running = true;
  await engine.tick(); await engine.runningScan;
  assert.ok(engine.opportunities.length > 0, 'actual RPC/pool scan must produce a profitable opportunity');
  const loanBefore = await weth.balanceOf(lender.target);
  // Execute the exact simulated transaction on the disposable local test chain.
  const hash = await provider.send('eth_sendTransaction', [finalTx]);
  const receipt = await provider.waitForTransaction(hash);
  assert.equal(receipt.status, 1);
  const result = receipt.logs.flatMap(log => { try { return [arb.parseLog(log)]; } catch { return []; } }).find(log => log?.name === 'ArbitrageExecuted');
  assert.ok(result); assert.ok(result.args.userProfit >= c.minNetProfit);
  assert.equal(await weth.balanceOf(lender.target), loanBefore);
  assert.equal(await weth.balanceOf(executor.target), 0n);
  assert.equal(await weth.allowance(executor.target, lender.target), 0n);
  assert.equal(await weth.balanceOf(user.address), result.args.userProfit);
  assert.equal(await weth.balanceOf(sender.address), result.args.cost);
  assert.equal(await weth.balanceOf(owner.address), result.args.operatorProfit);
  process.stdout.write(`PASS: real Node RPC/quotes/optimizer/calldata -> local executor -> same-transaction repayment and 90/10 payout (${result.args.userProfit} raw user profit)\n`);
} finally {
  if (engine) { engine.stop(); await engine.runningScan; await engine.journal.close(); }
  provider?.destroy(); node.kill('SIGTERM');
}
