import { readFile } from 'node:fs/promises';
import { parseArgs } from 'node:util';
import { Wallet } from './vendor/ethers.js';
import { validateConfig } from './config.mjs';
import { ReadRpc, PrivateRelay } from './rpc.mjs';
import { PoolReader } from './pools.mjs';
import { Journal, json } from './journal.mjs';
import { Engine } from './engine.mjs';
import { statusServer } from './status.mjs';

const { values } = parseArgs({ options: {
  config: { type: 'string' }, live: { type: 'boolean', default: false }, once: { type: 'boolean', default: false },
  keystore: { type: 'string' }, 'password-fd': { type: 'string' }, 'no-status': { type: 'boolean', default: false },
} });

let engine, server;
try {
  if (!values.config) throw new Error('Usage: node engine/cli.mjs --config <reviewed-config.json> [--once] [--live --keystore <encrypted-json> --password-fd <fd>]');
  if (values.live && values.once) throw new Error('--live requires continuous monitoring; omit --once');
  const config = validateConfig(JSON.parse(await readFile(values.config, 'utf8')));
  let signer = null;
  if (values.live) {
    if (!values.keystore || !/^\d+$/.test(values['password-fd'] ?? '')) throw new Error('Live mode requires an encrypted keystore and password file descriptor');
    const fd = Number(values['password-fd']);
    if (!Number.isSafeInteger(fd) || fd < 3) throw new Error('Password fd must be an inherited descriptor >= 3');
    // Only the owner-run process reads these explicitly supplied inputs, never an environment or a default wallet.
    const password = (await readFile(`/proc/self/fd/${fd}`, 'utf8')).replace(/\r?\n$/, '');
    signer = await Wallet.fromEncryptedJson(await readFile(values.keystore, 'utf8'), password);
  }
  const rpc = new ReadRpc(config.readRpc);
  const journal = new Journal(config.stateDirectory, { chainId: config.chainId.toString(), executor: config.executor, user: config.user, sender: config.sender });
  engine = new Engine({ config, rpc, pools: new PoolReader(rpc, config), journal, signer,
    relay: signer ? new PrivateRelay(signer) : null, live: values.live });
  engine.on('diagnostic', message => process.stderr.write(`${message}\n`));
  engine.on('state', state => process.stdout.write(`${json({ status: state.status, block: state.head?.number, opportunities: state.opportunities.length, pending: state.pending?.hash })}\n`));
  if (!values['no-status']) {
    server = statusServer(engine, config.statusPort);
    await new Promise((resolve, reject) => { server.once('listening', resolve); server.once('error', reject); });
    server.on('error', error => { process.stderr.write(`Status server: ${error.message}\n`); engine.stop(); });
  }
  process.once('SIGINT', () => engine.stop()); process.once('SIGTERM', () => engine.stop());
  if (values.once) process.stdout.write(`${json(await engine.once())}\n`); else await engine.start();
} catch (error) {
  process.stderr.write(`${error.message}\n`); process.exitCode = 1;
} finally { if (server) { server.close(); server.closeAllConnections(); } }
