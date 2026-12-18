import assert from 'node:assert/strict';
import { execFile, spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { cp, mkdir, mkdtemp, readFile, rm, stat, symlink, writeFile } from 'node:fs/promises';
import { createServer } from 'node:https';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const exec = promisify(execFile);
const [app] = process.argv.slice(2);
assert.ok(app && process.argv.length === 3, 'Usage: node scripts/smoke-remote-git-ios.mjs /path/to/Debug.app');
const root = fileURLToPath(new URL('../', import.meta.url));
const run = randomUUID().toUpperCase();
const artifacts = join(root, '.artifacts', 'libgit2-ios', 'remote-simulator', run);
const scratch = await mkdtemp(join(tmpdir(), 'dsh-remote-git-'));
const environment = {
  PATH: '/usr/bin:/bin',
  GIT_CONFIG_GLOBAL: '/dev/null',
  GIT_CONFIG_NOSYSTEM: '1',
  GIT_TERMINAL_PROMPT: '0',
  GIT_AUTHOR_NAME: 'Remote Git Fixture',
  GIT_AUTHOR_EMAIL: 'remote-git@example.invalid',
  GIT_COMMITTER_NAME: 'Remote Git Fixture',
  GIT_COMMITTER_EMAIL: 'remote-git@example.invalid'
};
const counts = { advertisements: 0, uploads: 0, packResponses: 0, redirects: 0, redirectedRequests: 0, invalidTLSConnections: 0, invalidTLSHTTP: 0 };
const auth = { anonymousChallenges: 0, rejectedCredentials: 0, authenticatedAdvertisements: 0, authenticatedUploads: 0,
  authenticatedPacks: 0, authenticatedRedirects: 0, otherOriginHTTP: 0, otherOriginCredential: 0 };
const pushes = { challenges: 0, ads: 0, sent: 0, raced: 0, lostAcknowledgement: 0 };
let simulator;
let server;
let badCertificateServer;
let otherOriginServer;
let serverFailure;

async function git(directory, ...args) {
  return (await exec('/usr/bin/git', ['-C', directory, '-c', 'core.hooksPath=/dev/null', ...args],
    { env: environment, timeout: 30_000 })).stdout.trim();
}

async function makeFixture() {
  const work = join(scratch, 'work');
  const repos = join(scratch, 'repositories');
  const bare = join(repos, 'fixture.git');
  await mkdir(work);
  await mkdir(repos);
  await git(work, 'init', '-b', 'main');
  await writeFile(join(work, 'fixture.txt'), 'baseline\n');
  await git(work, 'add', 'fixture.txt');
  await git(work, 'commit', '-qm', 'Fixture baseline');
  await writeFile(join(work, 'fixture.txt'), 'first remote tip\n');
  await git(work, 'commit', '-qam', 'First fixture tip');
  const oldCommit = await git(work, 'rev-parse', 'HEAD');
  await writeFile(join(work, 'fixture.txt'), 'second remote tip\n');
  const notes = join(work, 'notes');
  await mkdir(notes);
  await writeFile(join(notes, '说明.txt'), 'checked out from Git\n');
  await writeFile(join(work, '.gitattributes'), '*.txt text eol=crlf\n');
  await git(work, 'add', '.gitattributes', 'fixture.txt', 'notes');
  await git(work, 'commit', '-qm', 'Second fixture tip');
  const newCommit = await git(work, 'rev-parse', 'HEAD');

  await git(work, 'switch', '-q', '-c', 'checkout-link');
  await symlink('fixture.txt', join(work, 'fixture-link'));
  await git(work, 'add', 'fixture-link');
  await git(work, 'commit', '-qm', 'Checkout with a symbolic link');
  await git(work, 'switch', '-q', '-c', 'checkout-oversize', 'main');
  await writeFile(join(work, 'large.bin'), Buffer.alloc(16 * 1024 * 1024 + 1, 1));
  await git(work, 'add', 'large.bin');
  await git(work, 'commit', '-qm', 'Checkout exceeding the file budget');
  await git(work, 'switch', '-q', 'main');
  await git(work, 'clone', '--bare', '--no-hardlinks', '.', bare);
  await git(bare, 'update-ref', 'refs/heads/main', oldCommit);
  return { repos, bare, oldCommit, newCommit };
}

async function makePushFixture(repos) {
  const work = join(scratch, 'push-source');
  const bare = join(repos, 'push.git');
  await mkdir(work);
  await git(work, 'init', '-b', 'main');
  const file = join(work, 'push-fixture.txt');
  await writeFile(file, 'old remote tip\n');
  await git(work, 'add', 'push-fixture.txt');
  await git(work, 'commit', '-qm', 'Push baseline');
  const before = await git(work, 'rev-parse', 'HEAD');
  await git(work, 'clone', '--bare', '--no-hardlinks', '.', bare);
  await git(bare, 'config', 'http.receivepack', 'true');
  await git(bare, 'config', 'receive.denyNonFastForwards', 'true');
  await writeFile(file, 'selected committed tip\n');
  await git(work, 'commit', '-qam', 'Approved upload');
  const tip = await git(work, 'rev-parse', 'HEAD');
  await writeFile(file, 'later committed tip\n');
  await git(work, 'commit', '-qam', 'Second approved upload');
  const next = await git(work, 'rev-parse', 'HEAD');
  await git(work, 'reset', '--soft', tip);
  return { work, bare, before, tip, next };
}

async function certificates() {
  const ca = join(scratch, 'ca.pem');
  const caKey = join(scratch, 'ca-key.pem');
  await exec('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
    '-subj', '/CN=DSH Isolated Git Fixture CA', '-keyout', caKey, '-out', ca]);
  async function leaf(label, san) {
    const cert = join(scratch, label + '.pem');
    const key = join(scratch, label + '-key.pem');
    const csr = join(scratch, label + '.csr');
    const config = join(scratch, label + '.conf');
    await writeFile(config, 'subjectAltName=' + san + '\nextendedKeyUsage=serverAuth\n');
    await exec('openssl', ['req', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=DSH Git Fixture',
      '-keyout', key, '-out', csr]);
    await exec('openssl', ['x509', '-req', '-in', csr, '-days', '1', '-CA', ca, '-CAkey', caKey,
      '-CAcreateserial', '-extfile', config, '-out', cert]);
    return { key: await readFile(key), cert: await readFile(cert), minVersion: 'TLSv1.2' };
  }
  return { ca, trusted: await leaf('trusted', 'IP:127.0.0.1'), wrongHost: await leaf('wrong-host', 'DNS:wrong.invalid') };
}

async function gitBackend(request, target, fixture, checkInput) {
  const data = [];
  let inputSize = 0;
  for await (const chunk of request) {
    inputSize += chunk.length;
    assert.ok(inputSize <= 1024 * 1024);
    data.push(chunk);
  }
  const input = Buffer.concat(data);
  if (checkInput) checkInput(input);
  const child = spawn('/usr/bin/git', ['http-backend'], {
    stdio: ['pipe', 'pipe', 'pipe'],
    env: {
      ...environment,
      GIT_PROJECT_ROOT: fixture.repos,
      GIT_HTTP_EXPORT_ALL: '1',
      PATH_INFO: target.pathname,
      QUERY_STRING: target.search.slice(1),
      REQUEST_METHOD: request.method,
      CONTENT_TYPE: request.headers['content-type'] ?? '',
      CONTENT_LENGTH: String(input.length),
      REMOTE_ADDR: '127.0.0.1'
    }
  });
  const childClose = once(child, 'close');
  child.stderr.resume();
  child.stdin.end(input);
  const output = [];
  for await (const chunk of child.stdout) output.push(chunk);
  const [code] = await childClose;
  assert.equal(code, 0, 'Synthetic Git backend did not finish');
  const bytes = Buffer.concat(output);
  const split = bytes.indexOf('\r\n\r\n');
  assert.ok(split > 0, 'Expected a Git CGI response');
  const headers = bytes.subarray(0, split).toString('ascii');
  const type = /^Content-Type: (.+)$/im.exec(headers);
  assert.ok(type, 'Missing Git response type');
  assert.ok(!/^Status: (?!200)/im.test(headers), headers);
  return { type: type[1].trim(), body: bytes.subarray(split + 4) };
}

async function listen(service) {
  const ready = once(service, 'listening');
  service.listen(0, '127.0.0.1');
  await ready;
  return service.address().port;
}

const simctl = (...args) => exec('xcrun', ['simctl', ...args], { timeout: 150_000 });

try {
  assert.ok((await stat(resolve(app))).isDirectory());
  const bundle = (await exec('/usr/bin/plutil', ['-extract', 'CFBundleIdentifier', 'raw', '-o', '-',
    join(resolve(app), 'Info.plist')])).stdout.trim();
  await mkdir(artifacts, { recursive: true });
  console.log('HTTPS Git simulator artifacts:', artifacts);
  const fixture = await makeFixture();
  const push = await makePushFixture(fixture.repos);
  const certificate = await certificates();
  const expectedAuthorization = 'Basic ' + Buffer.from('fixture-git:fixture-' + run.toLowerCase()).toString('base64');
  otherOriginServer = createServer(certificate.trusted, (request, response) => {
    auth.otherOriginHTTP++;
    if (request.headers.authorization !== undefined) auth.otherOriginCredential++;
    response.writeHead(404).end();
  });
  const otherOriginPort = await listen(otherOriginServer);
  server = createServer(certificate.trusted, async (request, response) => {
    try {
      const target = new URL(request.url, 'https://127.0.0.1');
      const pushing = /^\/(push|push-race|push-uncertain|push-redirect)\.git\/(info\/refs|git-receive-pack)$/.exec(target.pathname);
      if (pushing) {
        if (request.headers.authorization !== expectedAuthorization) {
          pushes.challenges++;
          response.writeHead(401, { 'WWW-Authenticate': 'Basic realm="DSH Push Fixture"' }).end();
          return;
        }
        const mode = pushing[1];
        const advertising = pushing[2] === 'info/refs';
        target.pathname = '/push.git/' + pushing[2];
        if (advertising) {
          assert.equal(request.method, 'GET');
          assert.equal(target.searchParams.get('service'), 'git-receive-pack');
          pushes.ads++;
          if (mode === 'push-redirect') {
            response.writeHead(302, { location: 'https://127.0.0.1:' + otherOriginPort + '/push.git/info/refs?service=git-receive-pack' }).end();
            return;
          }
          const result = await gitBackend(request, target, fixture);
          if (mode === 'push-race') {
            await git(push.bare, 'update-ref', 'refs/heads/main', push.before, push.tip);
            pushes.raced++;
          }
          response.writeHead(200, { 'Content-Type': result.type, 'Content-Length': result.body.length }).end(result.body);
          return;
        }
        assert.equal(request.method, 'POST');
        assert.equal(request.headers['content-type'], 'application/x-git-receive-pack-request');
        pushes.sent++;
        const result = await gitBackend(request, target, fixture, input => {
          const previous = mode === 'push-race' ? push.tip : push.before;
          const updated = mode === 'push' ? push.tip : push.next;
          const command = input.subarray(4, input.indexOf(0)).toString('ascii');
          assert.equal(command, `${previous} ${updated} refs/heads/main`);
          assert.ok(input.includes(Buffer.from('PACK')));
        });
        if (mode === 'push-race') {
          assert.equal(await git(push.bare, 'rev-parse', 'refs/heads/main'), push.before);
        } else if (mode === 'push-uncertain') {
          assert.equal(await git(push.bare, 'rev-parse', 'refs/heads/main'), push.next);
          pushes.lostAcknowledgement++;
          response.destroy();
          return;
        } else {
          assert.equal(await git(push.bare, 'rev-parse', 'refs/heads/main'), push.tip);
        }
        response.writeHead(200, { 'Content-Type': result.type, 'Content-Length': result.body.length }).end(result.body);
        return;
      }
      if (target.pathname.startsWith('/private.git/') || target.pathname.startsWith('/private-redirect.git/')) {
        const presented = request.headers.authorization;
        if (presented !== expectedAuthorization) {
          if (presented === undefined) auth.anonymousChallenges++;
          else auth.rejectedCredentials++;
          response.writeHead(401, { 'WWW-Authenticate': 'Basic realm="DSH Git Fixture"' }).end();
          return;
        }
        if (target.pathname === '/private-redirect.git/info/refs') {
          auth.authenticatedRedirects++;
          response.writeHead(302, { location: 'https://127.0.0.1:' + otherOriginPort + '/private.git/info/refs?service=git-upload-pack' }).end();
          return;
        }
        if (target.pathname === '/private.git/info/refs') {
          assert.equal(request.method, 'GET');
          assert.equal(target.searchParams.get('service'), 'git-upload-pack');
          auth.authenticatedAdvertisements++;
        } else {
          assert.equal(request.method, 'POST');
          assert.equal(target.pathname, '/private.git/git-upload-pack');
          auth.authenticatedUploads++;
        }
        target.pathname = target.pathname.replace('/private.git/', '/fixture.git/');
        const result = await gitBackend(request, target, fixture);
        if (request.method === 'POST' && result.body.includes(Buffer.from('PACK'))) auth.authenticatedPacks++;
        response.writeHead(200, { 'Content-Type': result.type, 'Content-Length': result.body.length }).end(result.body);
        return;
      }
      assert.ok(request.headers.authorization === undefined, 'A public Git request carried an unexpected credential');
      if (target.pathname === '/redirect.git/info/refs') {
        counts.redirects++;
        response.writeHead(302, { location: '/redirected.git/info/refs?service=git-upload-pack' }).end();
        return;
      }
      if (target.pathname.startsWith('/redirected.git/')) {
        counts.redirectedRequests++;
        response.writeHead(404).end();
        return;
      }
      if (target.pathname === '/fixture.git/info/refs') {
        assert.equal(request.method, 'GET');
        assert.equal(target.searchParams.get('service'), 'git-upload-pack');
        counts.advertisements++;
      } else {
        assert.equal(request.method, 'POST');
        assert.equal(target.pathname, '/fixture.git/git-upload-pack');
        counts.uploads++;
      }
      const result = await gitBackend(request, target, fixture);
      if (request.method === 'POST' && result.body.includes(Buffer.from('PACK'))) {
        counts.packResponses++;
        if (counts.packResponses === 1) await git(fixture.bare, 'update-ref', 'refs/heads/main', fixture.newCommit);
      }
      response.writeHead(200, { 'Content-Type': result.type, 'Content-Length': result.body.length }).end(result.body);
    } catch (error) {
      serverFailure = error.message;
      response.writeHead(500).end();
    }
  });
  badCertificateServer = createServer(certificate.wrongHost, (_request, response) => {
    counts.invalidTLSHTTP++;
    response.writeHead(400).end();
  });
  badCertificateServer.on('connection', () => { counts.invalidTLSConnections++; });
  const port = await listen(server);
  const invalidPort = await listen(badCertificateServer);

  const created = await simctl('create', 'DSH HTTPS Git ' + run.slice(0, 8),
    'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro-Max', 'com.apple.CoreSimulator.SimRuntime.iOS-26-3');
  simulator = created.stdout.trim();
  assert.match(simulator, /^[A-Fa-f0-9-]{36}$/);
  await simctl('boot', simulator);
  await simctl('bootstatus', simulator, '-b');
  await simctl('keychain', simulator, 'add-root-cert', certificate.ca);
  await simctl('install', simulator, resolve(app));
  const container = (await simctl('get_app_container', simulator, bundle, 'data')).stdout.trim();
  const pushInputs = join(container, 'Documents', 'DSHGitPush-' + run);
  await mkdir(pushInputs, { recursive: true });
  await cp(push.work, join(pushInputs, 'source'), { recursive: true });
  await writeFile(join(pushInputs, 'commits.json'), JSON.stringify({ before: push.before, tip: push.tip, next: push.next }));
  await simctl('launch', '--terminate-running-process', simulator, bundle, '--dsh-remote-git-smoke',
    run, String(port), String(invalidPort), fixture.oldCommit, fixture.newCommit, String(otherOriginPort));
  let report;
  for (let attempt = 0; attempt < 180; attempt++) {
    try { report = JSON.parse(await readFile(join(container, 'Documents', 'DSHRemoteGit-' + run + '.json'), 'utf8')); break; }
    catch (error) { if (error.code !== 'ENOENT') throw error; }
    await delay(350);
  }
  assert.ok(report, 'The simulator did not write an HTTPS Git report');
  const remoteAfterPush = await git(push.bare, 'rev-parse', 'refs/heads/main');
  await writeFile(join(artifacts, 'report.json'), JSON.stringify({ ...report, requests: counts, authentication: auth,
    push: { ...pushes, remoteAfterPush, expectedFinalTip: push.next },
    fixture: { branch: 'main', oldCommit: fixture.oldCommit, newCommit: fixture.newCommit } }, null, 2) + '\n');
  assert.equal(serverFailure, undefined);
  assert.equal(report.passed, true, report.error ?? JSON.stringify(report.checks));
  assert.ok(counts.uploads >= 2);
  assert.ok(counts.invalidTLSConnections >= 1);
  assert.deepEqual(counts, { advertisements: 4, uploads: counts.uploads, packResponses: 4, redirects: 1,
    redirectedRequests: 0, invalidTLSConnections: counts.invalidTLSConnections, invalidTLSHTTP: 0 });
  assert.ok(auth.authenticatedUploads >= 1);
  assert.deepEqual(auth, { anonymousChallenges: 4, rejectedCredentials: 1, authenticatedAdvertisements: 1,
    authenticatedUploads: auth.authenticatedUploads, authenticatedPacks: 1, authenticatedRedirects: 1,
    otherOriginHTTP: 0, otherOriginCredential: 0 });
  assert.deepEqual(pushes, { challenges: 6, ads: 6, sent: 3, raced: 1, lostAcknowledgement: 1 });
  assert.deepEqual(await git(push.bare, 'for-each-ref', '--format=%(refname)'), 'refs/heads/main');
  assert.equal(remoteAfterPush, push.next);
  console.log('Verified native HTTPS Git checkout and exact fast-forward push, including server ref races and lost acknowledgements.');
} finally {
  for (const service of [server, badCertificateServer, otherOriginServer]) {
    service?.closeAllConnections();
    service?.close();
  }
  try {
    if (simulator) {
      await simctl('shutdown', simulator).catch(() => {});
      await simctl('delete', simulator);
    }
  } finally {
    await rm(scratch, { recursive: true, force: true });
  }
}
