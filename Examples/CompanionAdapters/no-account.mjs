import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { createServer } from 'node:net';
import { once } from 'node:events';
import { mkdir, mkdtemp, realpath, rm, writeFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const profile = fileURLToPath(new URL('no-account.sb', import.meta.url));
const execute = promisify(execFile);

async function verifyIsolation(t, executable, args) {
  // This synthetic canary is intentionally outside the fixture's allowed directories.
  const outside = await mkdtemp(join(homedir(), '.dsh-acp-isolation-canary-'));
  t.after(() => rm(outside, { recursive: true, force: true }));
  const file = join(outside, 'canary');
  await writeFile(file, 'DSH synthetic isolation check', { mode: 0o600 });
  const listener = createServer(connection => connection.destroy());
  t.after(() => listener.close());
  listener.listen(0, '127.0.0.1');
  await once(listener, 'listening');
  const { stdout } = await execute(executable, [...args, '-e', `
    const fs = require('node:fs');
    const net = require('node:net');
    const denied = error => ['EPERM', 'EACCES'].includes(error?.code);
    try { fs.readFileSync(process.argv[1]); process.exit(1); }
    catch (error) { if (!denied(error)) process.exit(2); }
    try { fs.writeFileSync(process.argv[1], 'unexpected write'); process.exit(3); }
    catch (error) { if (!denied(error)) process.exit(4); }
    const client = net.connect(Number(process.argv[2]), '127.0.0.1');
    client.once('connect', () => process.exit(5));
    client.once('error', error => {
      if (!denied(error)) process.exit(6);
      console.log('isolated');
    });
  `, file, String(listener.address().port)], { timeout: 6000 });
  assert.equal(stdout.trim(), 'isolated');
}

export async function makeClaudeFixture(t, directory, dependencies) {
  const executable = '/usr/bin/sandbox-exec';
  const fixture = await realpath(directory);
  const adapterModules = await realpath(join(dependencies, 'node_modules'));
  const node = await realpath(process.execPath);
  const state = join(fixture, 'claude-state');
  const scratch = join(fixture, 'claude-temp');
  await mkdir(state, { mode: 0o700 });
  await mkdir(scratch, { mode: 0o700 });
  const args = [
    '-f', profile, '-D', 'fixture=' + fixture, '-D', 'dependencies=' + adapterModules,
    '-D', 'node_executable=' + node, '/usr/bin/env', '-i',
    'PATH=/usr/bin:/bin',
    'CLAUDE_AGENT_ACP_PROTOCOL=v1',
    'CLAUDE_CODE_TMPDIR=' + scratch,
    'CLAUDE_CONFIG_DIR=' + state,
    'ANTHROPIC_CONFIG_DIR=' + state,
    'DISABLE_NONESSENTIAL_TRAFFIC=1',
    node,
  ];
  await verifyIsolation(t, executable, args);
  return {
    executable,
    args: [...args, join(adapterModules, '@agentclientprotocol', 'claude-agent-acp', 'dist', 'index.js')],
    allowedModes: ['default', 'plan'],
  };
}

const shellQuote = value => "'" + value.replaceAll("'", "'\\''") + "'";

export async function makeCodexGuestFixture(t, directory, sshConfiguration) {
  const remoteRoot = '/tmp/dsh-codex-probe';
  const node = remoteRoot + '/node-v24.23.0-linux-arm64/bin/node';
  const adapter = remoteRoot + '/node_modules/@agentclientprotocol/codex-acp/dist/index.js';
  // The guest creates the same synthetic absolute path without mounting the host workspace.
  const fixture = await realpath(directory);
  const workspace = shellQuote(join(fixture, 'workspace'));
  const connection = [
    '-i', 'PATH=/usr/bin:/bin', '/usr/bin/ssh', '-F', await realpath(sshConfiguration), '-T',
    '-o', 'BatchMode=yes', '-o', 'IdentitiesOnly=yes', '-o', 'IdentityAgent=none',
    '-o', 'StrictHostKeyChecking=yes', 'lima-acp',
  ];
  const isolated = 'unshare --map-current-user -n -- /usr/bin/env -i PATH=/usr/bin:/bin';
  const canary = "console.log(Object.keys(require('node:os').networkInterfaces()).length ? 'network' : 'isolated')";
  const { stdout } = await execute('/usr/bin/env', [...connection,
    `sudo -n mkdir -p -- ${workspace} && sudo -n chown "$(id -u):$(id -g)" -- ${workspace} && ` +
    `${isolated} ${node} -e ${shellQuote(canary)}`], { timeout: 6000 });
  assert.equal(stdout.trim(), 'isolated');
  t.after(async () => {
    await execute('/usr/bin/env', [...connection,
      `sudo -n rmdir -- ${workspace} ${shellQuote(fixture)}`], { timeout: 6000 });
  });
  return {
    executable: '/usr/bin/env',
    args: [...connection,
      `cd ${workspace} && exec ${isolated} NO_BROWSER=1 INITIAL_AGENT_MODE=read-only ${node} ${adapter}`],
    allowedModes: ['read-only'],
  };
}
