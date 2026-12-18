import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { WorkspaceTerminal } from '../terminal.mjs';

test('cancels an active Node worker and preserves a bounded UTF-8 result on the next run', { timeout: 8_000 }, async t => {
  const workspace = await mkdtemp(join(tmpdir(), 'dsh-bundled-node-'));
  const terminal = new WorkspaceTerminal();
  t.after(async () => {
    await terminal.close();
    await rm(workspace, { force: true, recursive: true });
  });
  const parameters = {
    runId: 'node-worker-fixture',
    command: 'node',
    args: ['yaml-to-json'],
    stdin: '- 世界\n'.repeat(7000),
    timeoutMs: 5000,
  };
  const pending = terminal.run(workspace, parameters);
  assert.deepEqual(terminal.cancel(parameters.runId), { cancelled: true });
  assert.deepEqual(await pending, { stdout: '', stderr: '', exitCode: 124, cancelled: true, timedOut: false });
  const output = await terminal.run(workspace, parameters);
  assert.equal(output.exitCode, 0);
  assert.equal(output.cancelled, false);
  assert.equal(output.truncated, true);
  assert.match(output.stdout, /世界/);
  assert.doesNotMatch(output.stdout, /\uFFFD/);
  assert.ok(Buffer.byteLength(output.stdout) <= 64 * 1024);
});
