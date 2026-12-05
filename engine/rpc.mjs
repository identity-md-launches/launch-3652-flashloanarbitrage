import { id } from './vendor/ethers.js';

const READ_METHODS = new Set([
  'eth_chainId', 'eth_blockNumber', 'eth_getBlockByNumber', 'eth_getCode', 'eth_call',
  'eth_estimateGas', 'eth_getTransactionCount', 'eth_getTransactionReceipt', 'eth_getBalance', 'eth_getLogs',
]);
export const hex = value => `0x${BigInt(value).toString(16)}`;
export class RpcError extends Error {
  constructor(method, error) { super(`${method}: ${error.message ?? 'RPC failure'}`); this.code = error.code; this.data = error.data; }
}

async function post(url, body, headers, timeoutMs, fetcher) {
  const response = await fetcher(url, {
    method: 'POST', headers: { 'content-type': 'application/json', ...headers }, body,
    signal: AbortSignal.timeout(timeoutMs), redirect: 'error',
  });
  if (!response.ok) throw new Error(`RPC HTTP ${response.status}`);
  return response.json();
}

/// The reader has no transaction-sending or signing methods, regardless of its endpoint.
export class ReadRpc {
  constructor(url, { timeoutMs = 10_000, fetcher = fetch } = {}) {
    const parsed = new URL(url);
    if (!['https:', 'http:'].includes(parsed.protocol) || parsed.username || parsed.password) throw new Error('Invalid RPC URL');
    this.url = url; this.timeoutMs = timeoutMs; this.fetcher = fetcher; this.nextId = 1;
  }
  async request(method, params = []) {
    if (!READ_METHODS.has(method)) throw new Error(`Read RPC refuses ${method}`);
    const requestId = this.nextId++;
    const reply = await post(this.url, JSON.stringify({ jsonrpc: '2.0', id: requestId, method, params }), {}, this.timeoutMs, this.fetcher);
    if (reply.id !== requestId) throw new Error('RPC response id mismatch');
    if (reply.error) throw new RpcError(method, reply.error);
    if (reply.result === undefined) throw new Error('Missing RPC result');
    return reply.result;
  }
  async call(to, abi, method, args, block, extra = {}) {
    const data = abi.encodeFunctionData(method, args);
    const result = await this.request('eth_call', [{ ...extra, to, data }, block]);
    return abi.decodeFunctionResult(method, result);
  }
}

/// Flashbots Protect private-transaction API. No public-mempool fallback, redirects or send retries.
export class PrivateRelay {
  constructor(signer, { url = 'https://relay.flashbots.net', fetcher = fetch, timeoutMs = 10_000 } = {}) {
    if (url !== 'https://relay.flashbots.net') throw new Error('Only the Flashbots private relay is supported');
    this.url = url; this.signer = signer; this.fetcher = fetcher; this.timeoutMs = timeoutMs;
  }
  async request(method, params) {
    if (!['eth_sendPrivateTransaction', 'eth_cancelPrivateTransaction'].includes(method)) throw new Error('Private method refused');
    const body = JSON.stringify({ jsonrpc: '2.0', id: 1, method, params });
    const signature = await this.signer.signMessage(id(body));
    const reply = await post(this.url, body, { 'X-Flashbots-Signature': `${this.signer.address}:${signature}` }, this.timeoutMs, this.fetcher);
    if (reply.id !== 1 || reply.error || reply.result === undefined) throw new RpcError(method, reply.error ?? { message: 'Invalid relay response' });
    return reply.result;
  }
  send(raw, validUntilBlock) {
    return this.request('eth_sendPrivateTransaction', [{
      tx: raw, maxBlockNumber: hex(validUntilBlock),
      preferences: { fast: false, privacy: { hints: [], builders: ['flashbots'] } },
    }]);
  }
  cancel(hash) { return this.request('eth_cancelPrivateTransaction', [{ txHash: hash }]); }
}
