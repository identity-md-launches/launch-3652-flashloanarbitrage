import { createServer } from 'node:http';
import { json } from './journal.mjs';

/// Read-only local status feed. A frontend-facing service must add TLS and wallet authentication.
export function statusServer(engine, port) {
  const clients = new Set();
  const listener = state => { for (const response of clients) response.write(`data: ${json(state)}\n\n`); };
  engine.on('state', listener);
  const server = createServer((request, response) => {
    response.setHeader('Cache-Control', 'no-store');
    response.setHeader('X-Content-Type-Options', 'nosniff');
    // No CORS: a random public website must not read a local operator's opportunities.
    if (request.headers.origin || request.method !== 'GET'
      || ![`127.0.0.1:${port}`, `localhost:${port}`].includes(request.headers.host)) {
      response.writeHead(403); response.end(); return;
    }
    if (request.url === '/status') { response.setHeader('Content-Type', 'application/json'); response.end(json(engine.state())); }
    else if (request.url === '/events') {
      response.writeHead(200, { 'Content-Type': 'text/event-stream', Connection: 'keep-alive' });
      response.write(`data: ${json(engine.state())}\n\n`); clients.add(response);
      request.on('close', () => clients.delete(response));
    } else { response.writeHead(404); response.end(); }
  });
  server.on('close', () => { engine.off('state', listener); for (const client of clients) client.end(); });
  server.listen(port, '127.0.0.1'); return server;
}
