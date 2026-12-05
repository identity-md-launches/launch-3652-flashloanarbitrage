import { mkdir, readFile, rename, appendFile, open, unlink } from 'node:fs/promises';
import { join } from 'node:path';

export const json = value => JSON.stringify(value, (_, item) => typeof item === 'bigint' ? item.toString() : item);

export class Journal {
  constructor(directory, context) { this.directory = directory; this.context = context; this.pending = null; this.lock = null; }
  async init() {
    await mkdir(this.directory, { recursive: true, mode: 0o700 });
    this.lock = await open(join(this.directory, 'engine.lock'), 'wx', 0o600);
    try {
      const state = JSON.parse(await readFile(join(this.directory, 'state.json'), 'utf8'));
      if (state.version !== 1 || json(state.context) !== json(this.context)) throw new Error('Journal belongs to a different deployment, user or sender');
      this.pending = state.pending;
    } catch (error) {
      if (error.code !== 'ENOENT') { await this.close(); throw error; }
    }
  }
  async save(pending) {
    const temporary = join(this.directory, 'state.next.json');
    const file = await open(temporary, 'w', 0o600);
    try { await file.writeFile(json({ version: 1, context: this.context, pending })); await file.sync(); }
    finally { await file.close(); }
    await rename(temporary, join(this.directory, 'state.json'));
    const directory = await open(this.directory, 'r');
    try { await directory.sync(); } finally { await directory.close(); }
    this.pending = pending;
  }
  async record(event) {
    await appendFile(join(this.directory, 'trades.ndjson'), `${json({ time: new Date().toISOString(), ...event })}\n`, { mode: 0o600 });
  }
  async close() {
    if (this.lock) { await this.lock.close(); this.lock = null; await unlink(join(this.directory, 'engine.lock')); }
  }
}
