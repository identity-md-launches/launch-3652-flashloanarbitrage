import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdir, mkdtemp, readFile } from 'node:fs/promises';
import { Journal } from '../journal.mjs';

test('journal persists uncertain submissions, rejects overlapping workers and checks deployment identity', async () => {
  await mkdir('test/scratch', { recursive: true });
  const dir = await mkdtemp('test/scratch/journal-');
  const first = new Journal(dir, { chainId: '1' }); await first.init();
  const second = new Journal(dir, { chainId: '1' }); await assert.rejects(second.init(), { code: 'EEXIST' });
  await first.save({ hash: 'transaction', nonce: 7 }); await first.record({ type: 'submitted', profit: 1n }); await first.close();
  const restored = new Journal(dir, { chainId: '1' }); await restored.init();
  assert.deepEqual(restored.pending, { hash: 'transaction', nonce: 7 }); await restored.close();
  const wrong = new Journal(dir, { chainId: '2' }); await assert.rejects(wrong.init(), /different deployment/);
  assert.match(await readFile(`${dir}/trades.ndjson`, 'utf8'), /"profit":"1"/);
});
