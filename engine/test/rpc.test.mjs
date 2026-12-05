import test from 'node:test';
import assert from 'node:assert/strict';
import { ReadRpc, PrivateRelay } from '../rpc.mjs';
import { addr } from './helpers.mjs';

test('read transport cannot send, sign, trace or open a filter', async () => {
  let called = 0;
  const rpc = new ReadRpc('https://reader.example', { fetcher: async () => { called++; } });
  for (const method of ['eth_sendRawTransaction', 'eth_sendTransaction', 'eth_sign', 'debug_traceCall', 'eth_newFilter']) await assert.rejects(rpc.request(method));
  assert.equal(called, 0);
});
test('private transport uses expiry, authenticated body and no public fallback on errors', async () => {
  const calls = [], signer = { address: addr(1), async signMessage(message) { assert.match(message, /^0x[0-9a-f]{64}$/); return 'signature'; } };
  const relay = new PrivateRelay(signer, { fetcher: async (url, options) => { calls.push({ url, ...options }); throw Error('timeout'); } });
  await assert.rejects(relay.send('signed-private-bytes', 100n), /timeout/);
  assert.equal(calls.length, 1); assert.equal(calls[0].url, 'https://relay.flashbots.net'); assert.equal(calls[0].redirect, 'error');
  const body = JSON.parse(calls[0].body);
  assert.equal(body.method, 'eth_sendPrivateTransaction'); assert.equal(body.params[0].maxBlockNumber, '0x64');
  assert.deepEqual(body.params[0].preferences.privacy.hints, []);
  assert.equal(calls[0].headers['X-Flashbots-Signature'], `${signer.address}:signature`);
  assert.throws(() => new PrivateRelay(signer, { url: 'https://public.example' }));
});
test('RPC errors and wrong response ids are never interpreted as results', async () => {
  for (const reply of [{ id: 7, result: '0x1' }, { id: 1, error: { code: -1, message: 'revert' } }]) {
    const rpc = new ReadRpc('https://reader.example', { fetcher: async () => ({ ok: true, json: async () => reply }) });
    await assert.rejects(rpc.request('eth_chainId'));
  }
});
