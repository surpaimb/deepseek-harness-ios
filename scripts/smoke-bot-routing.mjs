import assert from 'node:assert/strict';
import { execFile, spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { cp, mkdir, mkdtemp, readFile, realpath, rm, symlink } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, relative, sep } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { startFixture } from '../Examples/VerificationApp/mock-model.mjs';

const root = fileURLToPath(new URL('..', import.meta.url));
const directory = await mkdtemp(join(tmpdir(), 'dsh-bot-routing-'));
const workspace = join(directory, 'workspace');
const stagedEngine = join(directory, 'engine');
const model = startFixture(0);
await once(model, 'listening');
await mkdir(workspace);

async function run(phase, testName) {
  const descriptor = join(directory, phase + '.json');
  const token = randomUUID();
  const runtime = spawn(process.execPath, [join(stagedEngine, 'main.mjs'), descriptor, token, join(directory, 'private')], {
    stdio: 'inherit',
  });
  const exited = once(runtime, 'exit');
  try {
    let ready;
    for (let attempt = 0; attempt < 300 && runtime.exitCode === null; attempt++) {
      try {
        ready = JSON.parse(await readFile(descriptor, 'utf8'));
        break;
      } catch (error) {
        if (error.code !== 'ENOENT') throw error;
        await delay(20);
      }
    }
    assert.ok(ready?.port, 'DSH runtime did not become ready');
    const rpc = async (method, params) => {
      const response = await fetch(`http://127.0.0.1:${ready.port}/rpc`, {
        method: 'POST',
        headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
        body: JSON.stringify({ id: method, method, params }),
        signal: AbortSignal.timeout(5000),
      });
      assert.equal(response.status, 200);
      const reply = await response.json();
      assert.ok(reply.result, `DSH ${method} failed`);
    };
    await rpc('initialize', {
      cwd: await realpath(workspace), provider: 'deepseek-official', model: 'deepseek-flash',
      apiKey: 'dsh-simulator-fixture', baseURL: `http://127.0.0.1:${model.address().port}`, approvalRequests: true,
    });
    const swiftArgs = ['test', '--jobs', '2', '--filter', testName];
    if (process.env.DSH_BOT_FIXTURE_SWIFT_BUILD) swiftArgs.push('--scratch-path', process.env.DSH_BOT_FIXTURE_SWIFT_BUILD);
    if (phase === 'resume') swiftArgs.push('--skip-build');
    const proof = await promisify(execFile)('swift', swiftArgs, {
      cwd: root,
      timeout: 75_000,
      env: { ...process.env, DSH_BOT_FIXTURE_PORT: String(ready.port), DSH_BOT_FIXTURE_TOKEN: token,
        DSH_BOT_FIXTURE_DIRECTORY: directory, DSH_BOT_FIXTURE_PHASE: phase },
    });
    process.stdout.write(proof.stdout);
    assert.ok(proof.stdout.includes(testName + "]' passed"), 'The Swift Bot fixture did not pass');
    await rpc('shutdown', {});
    const termination = await Promise.race([exited, delay(5_000, null, { ref: false })]);
    assert.deepEqual(termination, [0, null], 'The Bot fixture engine did not shut down cleanly');
  } catch (error) {
    if (error.stdout) process.stderr.write(error.stdout);
    if (error.stderr) process.stderr.write(error.stderr);
    throw error;
  } finally {
    if (runtime.exitCode === null) runtime.kill();
    await exited;
  }
}

try {
  const engine = join(root, 'engine');
  await cp(engine, stagedEngine, { recursive: true, filter: source => {
    const folder = relative(engine, source).split(sep)[0];
    return !['node_modules', 'test', 'DSBotRouting'].includes(folder);
  } });
  await symlink(await realpath(join(engine, 'node_modules')), join(stagedEngine, 'node_modules'), 'dir');
  await promisify(execFile)('bash', [join(root, 'scripts/stage-ios-ds-bot-routing.sh'), join(stagedEngine, 'DSBotRouting')]);
  await run('initial', 'testGroupRoutesWithOfficialLoopbackDSH');
  await run('resume', 'testGroupCollectsCompletedTurnAfterEngineRestart');
} finally {
  model.closeAllConnections();
  model.close();
  await rm(directory, { recursive: true, force: true });
}
