#!/usr/bin/env node
import { execFile, spawn } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'
import { once } from 'node:events'
import { mkdir, mkdtemp, readFile, realpath, rm, writeFile } from 'node:fs/promises'
import { createServer } from 'node:http'
import { tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { setTimeout as delay } from 'node:timers/promises'
import { promisify } from 'node:util'

const run = promisify(execFile)
const version = '0.3.0-rc.2'
const metadata = { version, locale: 'zh-CN', timezoneOffsetSeconds: 28_800 }
const title = 'Synthetic account fixture'
const user = 'fixture@example.invalid'

function check(condition, message) {
  if (!condition) throw new Error(message)
}

async function archiveAt(directory) {
  const chat = {
    id: 'fixture-chat', title, current_message_id: 2, inserted_at: '2026-12-12T02:00:00Z',
    messages: [
      { id: 1, role: 'USER', parent_id: null, status: 'FINISHED', inserted_at: '2026-12-12T02:00:01Z',
        fragments: [{ type: 'REQUEST', content: 'Which file should I open?' }] },
      { id: 2, role: 'ASSISTANT', parent_id: 1, status: 'FINISHED', inserted_at: '2026-12-12T02:00:02Z',
        fragments: [{ type: 'RESPONSE', content: 'Open the synthetic fixture.' }] },
    ],
  }
  const files = {
    'manifest.json': { export_format_version: 3 },
    'user.json': { email: user },
    'chat_session_index.json': [
      { id: chat.id, title, inserted_at: chat.inserted_at, updated_at: chat.messages[1].inserted_at, message_count: 2 },
    ],
    'chat_sessions/fixture-chat.json': chat,
  }
  const archiveRoot = join(directory, 'archive')
  await mkdir(join(archiveRoot, 'chat_sessions'), { recursive: true })
  await Promise.all(Object.entries(files).map(([path, value]) =>
    writeFile(join(archiveRoot, path), JSON.stringify(value), { mode: 0o600 })))
  const zip = join(directory, 'export.zip')
  await run('zip', ['-q', zip, ...Object.keys(files)], { cwd: archiveRoot })
  return readFile(zip)
}

async function accountFixture(archive) {
  const code = randomUUID()
  const token = randomUUID()
  const stats = { exchanges: 0, exportRequests: 0, taskReads: 0, downloads: 0, signOuts: 0 }
  let origin
  let callback
  let challenge
  let granted = false
  let fixtureError
  const server = createServer(async (request, res) => {
    try {
      const url = new URL(request.url, origin)
      const json = (bizCode, bizData) =>
        res.writeHead(200, { 'content-type': 'application/json' })
          .end(JSON.stringify({ code: 0, msg: '', data: { biz_code: bizCode, biz_msg: '', biz_data: bizData } }))
      if (request.method === 'POST' && url.pathname.startsWith('/auth-api/v0/dsh/')) {
        let body = ''
        for await (const chunk of request) {
          body += chunk
          check(body.length < 8192, 'Unexpected fixture request size')
        }
        const payload = JSON.parse(body)
        if (url.pathname.endsWith('/auth_init')) {
          const target = new URL(payload.redirect_uri)
          check(target.protocol === 'http:' && target.hostname === '127.0.0.1' &&
            target.port && target.pathname === '/oauth/callback', 'Unexpected callback origin')
          check(payload.code_challenge_method === 'S256' && typeof payload.state === 'string', 'Missing authorization proof')
          check(request.headers['x-client-locale'] === 'zh_CN', 'Locale mapping was not applied')
          callback = target
          callback.searchParams.set('state', payload.state)
          callback.searchParams.set('code', code)
          challenge = payload.code_challenge
          json(0, { authorize_url: `${origin}/dsh/authorize?authorize_id=fixture`, authorize_id: 'fixture', expires_in: 300 })
          return
        }
        if (url.pathname.endsWith('/auth_exchange')) {
          check(stats.exchanges === 0 && payload.code === code, 'Unexpected exchange code or replay')
          check(createHash('sha256').update(payload.code_verifier).digest('base64url') === challenge,
            'PKCE challenge did not match the verifier')
          check(payload.redirect_uri === `${callback.origin}/oauth/callback`, 'Callback changed during exchange')
          stats.exchanges++
          granted = true
          json(0, { token, authorized_url: `${origin}/dsh/authorized` })
          return
        }
      }
      if (url.pathname === '/dsh/authorize') {
        res.writeHead(302, { location: callback.href }).end()
        return
      }
      if (url.pathname === '/dsh/authorized') {
        res.writeHead(200).end('Authorized fixture')
        return
      }
      if (url.pathname === '/files/export.zip') {
        check(url.searchParams.get('signature') === 'fixture', 'Signed archive URL was not preserved')
        check(Object.keys(request.headers).every(name =>
          !name.startsWith('x-') && name !== 'authorization' && name !== 'cookie'), 'Grant escaped onto archive download')
        stats.downloads++
        res.writeHead(200, { 'content-type': 'application/zip', 'content-length': archive.length }).end(archive)
        return
      }
      if (!granted || request.headers['x-dsh-auth-token'] !== token) { res.writeHead(401).end(); return }
      switch (url.pathname) {
        case '/auth-api/v0/users/current':
          json(0, { id: 'fixture-user', email: 'f***@example.invalid', id_profile: { name: 'Fixture', picture: null } })
          return
        case '/auth-api/v0/users/logout':
          stats.signOuts++
          granted = false
          json(0, null)
          return
        case '/api/v0/chat_history/export':
          stats.exportRequests++
          json(2, null)
          return
        case '/api/v0/chat_history/download': {
          stats.taskReads++
          const timestamp = Math.floor(Date.now() / 1000) - 60
          json(0, stats.taskReads === 1
            ? { status: 'PENDING', history_download_url: null, exported_at: null, expires_at: null }
            : { status: 'FINISHED', history_download_url: `${origin}/files/export.zip?signature=fixture`,
              exported_at: timestamp, expires_at: timestamp + 3600 })
          return
        }
        default:
          res.writeHead(404).end()
      }
    } catch (error) {
      fixtureError = error.message
      res.writeHead(500).end()
    }
  })
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  origin = `http://127.0.0.1:${server.address().port}`
  return {
    origin, stats,
    check() { check(!fixtureError, fixtureError) },
    close() {
      return new Promise((done) => {
        server.close(done)
        server.closeAllConnections()
      })
    },
  }
}

async function startHost(launcher, directory, workspace, mockOrigin) {
  const home = join(directory, 'home')
  await mkdir(home, { mode: 0o700 })
  const overlay = join(directory, 'fixture.patch.yml')
  await writeFile(overlay, [
    '- id: deepseek-account',
    '  config:',
    `    platformOrigin: ${JSON.stringify(mockOrigin)}`,
    `    harnessOrigin: ${JSON.stringify(mockOrigin)}`,
    '    allowLoopbackHttp: true',
    '- id: deepseek-chat-import',
    '  config:',
    '    exportPollIntervalMs: 50',
    '    maxSessions: 2',
  ].join('\n') + '\n', { mode: 0o600 })
  const env = {
    HOME: home, DSH_HOME: home, DSH_TELEMETRY_DISABLED: '1',
    PATH: [dirname(process.execPath), '/usr/bin', '/bin'].join(':'),
    TMPDIR: directory,
  }
  const host = spawn(process.execPath,
    [launcher, 'web', '--patch', overlay, '--host', '127.0.0.1', '--port', '0', '--no-open'],
    { cwd: workspace, env, stdio: ['ignore', 'pipe', 'pipe'] })
  const exit = once(host, 'exit')
  let startup = ''
  host.stdout.setEncoding('utf8').on('data', (chunk) => { startup = (startup + chunk).slice(-16_384) })
  host.stderr.resume()
  try {
    for (let attempt = 0; attempt < 300; attempt++) {
      // The launcher prints its owner login URL. Do not log the URL or its token.
      const match = startup.match(/http:\/\/127\.0\.0\.1:\d+\/[?][^\s\u001b]+/u)
      if (match) return { host, exit, loginUrl: new URL(match[0]) }
      check(host.exitCode === null, `Official Web Host exited with code ${host.exitCode}`)
      await delay(100)
    }
    throw new Error('Official Web Host did not announce an owner URL')
  } catch (error) {
    await stopHost({ host, exit })
    throw error
  }
}

async function stopHost({ host, exit }) {
  if (host.exitCode !== null || host.signalCode !== null) return
  host.kill('SIGTERM')
  await Promise.race([exit, delay(3000, undefined, { ref: false })])
  if (host.exitCode === null && host.signalCode === null) {
    host.kill('SIGKILL')
    await exit
  }
}

async function main() {
  check(process.argv.length === 3, 'Usage: node scripts/smoke-official-deepseek-account.mjs <official dsh lib/bin.js>')
  const launcher = await realpath(resolve(process.argv[2]))
  const manifest = JSON.parse(await readFile(join(dirname(launcher), '..', 'package.json'), 'utf8'))
  check(manifest.name === '@deepseek-ai/dsh' && manifest.version === version, `Expected official DSH ${version}`)
  const directory = await mkdtemp(join(tmpdir(), 'dsh-account-smoke-'))
  let fixture
  let host
  try {
    const workspace = join(directory, 'workspace')
    await mkdir(workspace)
    fixture = await accountFixture(await archiveAt(directory))
    host = await startHost(launcher, directory, await realpath(workspace), fixture.origin)
    const login = await fetch(host.loginUrl, { redirect: 'manual' })
    check(login.status === 303 && login.headers.get('set-cookie'), 'Official Host owner login failed')
    const cookie = login.headers.get('set-cookie').split(';', 1)[0]
    await login.body?.cancel()
    const origin = host.loginUrl.origin
    async function post(path, body) {
      const response = await fetch(new URL(path, origin), {
        method: 'POST', redirect: 'error', signal: AbortSignal.timeout(12_000),
        headers: { 'content-type': 'application/json', origin, cookie }, body: JSON.stringify(body),
      })
      check(response.ok, `Official Host ${path} returned HTTP ${response.status}`)
      return response
    }
    async function rpc(endpoint, args = {}, expectFailure = false) {
      const rpcId = randomUUID()
      const response = await post(`/api/${endpoint}`, {
        type: 'client-request', rpcId, method: endpoint, payload: { args },
      })
      const frame = await response.json()
      check(frame.rpcId === rpcId && frame.result?.ok === !expectFailure, `Unexpected official Host outcome for ${endpoint}`)
      return frame.result.value
    }

    check((await rpc('account/getState')).status === 'signed-out', 'Isolated Host unexpectedly held an account grant')
    check((await rpc('deepseekChatImport/limits')).account, 'Official account import is not mounted')
    await rpc('account/startSignIn', { client: metadata, callbackOrigin: 'http://192.0.2.2:9876', loginSource: 'web' }, true)
    check((await rpc('account/getState')).attempt === null, 'Non-loopback sign-in started an attempt')
    let signIn = await rpc('account/startSignIn', { client: metadata, callbackOrigin: origin, loginSource: 'web' })
    for (let attempt = 0; signIn.attempt?.phase === 'initializing' && attempt < 50; attempt++) {
      await delay(100)
      signIn = await rpc('account/getState')
    }
    check(signIn.attempt?.phase === 'waiting-browser', 'Official Host did not start browser sign-in')
    const browser = new URL(signIn.attempt.authorizeUrl)
    check(browser.origin === fixture.origin && browser.pathname === '/dsh/authorize', 'Authorization escaped loopback fixture')
    const browserResponse = await fetch(browser, { redirect: 'manual' })
    check(browserResponse.status === 302, 'Fixture sign-in did not return a callback')
    const callback = new URL(browserResponse.headers.get('location'))
    check(callback.origin === origin && callback.pathname === '/oauth/callback', 'Callback escaped official loopback Host')
    const badState = new URL(callback)
    badState.searchParams.set('state', 'invalid-fixture-state')
    check((await fetch(badState, { redirect: 'manual' })).status === 400, 'Invalid state was not rejected')
    const exchanged = await fetch(callback, { redirect: 'manual' })
    check(exchanged.status === 302 && new URL(exchanged.headers.get('location')).origin === fixture.origin,
      'Official PKCE exchange did not finish')
    check((await rpc('account/getState')).status === 'credential-stored', 'Authenticated grant was not committed')
    check((await rpc('account/getProfile', { client: metadata }))?.status === 'ready', 'Profile did not validate the grant')

    const registered = await rpc('workspace/create', { request: { path: workspace } })
    const { workspaceId } = registered.workspace
    const imported = await post('/api/deepseek-chat-import/account', { workspaceId, client: metadata })
    const lines = (await imported.text()).trim().split('\n').map(line => JSON.parse(line))
    const report = lines.at(-1)?.outcome
    check(lines.some(line => line.type === 'export' && line.state === 'waiting'), 'Export wait state was not streamed')
    check(lines.some(line => line.type === 'download') && lines.some(line => line.type === 'progress'),
      'Archive download or import progress was not streamed')
    check(report?.ok && report.value?.sessionIds?.length === 1 && Number.isSafeInteger(report.reusedExportAt),
      'Expected one imported session with reused-export time')
    const sessionId = report.value.sessionIds[0]
    const sessions = await rpc('session/list', { _request: {} })
    check(sessions.items?.some(session => session.sessionId === sessionId), 'Imported session is not listed')
    const history = JSON.stringify(await rpc('session/page', { request: { address: { kind: 'session', sessionId } } }))
    check(history.includes('Which file should I open?') && history.includes('Open the synthetic fixture.') &&
      !history.includes(user), 'Imported history lost the transcript or included account metadata')

    check((await rpc('account/signOut', { client: metadata })).status === 'signed-out', 'Sign-out did not clear the grant')
    const denied = await post('/api/deepseek-chat-import/account', { workspaceId, client: metadata })
    const deniedOutcome = JSON.parse((await denied.text()).trim().split('\n').at(-1)).outcome
    check(deniedOutcome?.ok === false && deniedOutcome.error?.reason === 'signed-out', 'Signed-out import was not refused')
    for (let attempt = 0; fixture.stats.signOuts === 0 && attempt < 50; attempt++) await delay(100)
    fixture.check()
    const { exchanges, exportRequests, taskReads, downloads, signOuts } = fixture.stats
    check(exchanges === 1 && exportRequests === 1 && taskReads === 2 && downloads === 1 && signOuts === 1,
      'Unexpected fixture operation counts')
    process.stdout.write(JSON.stringify({
      harnessVersion: version, fixture: 'loopback', nonLoopbackCallbackRejected: true,
      invalidStateRejected: true, pkceVerified: true,
      profileVerified: true, reusedExport: true, importedSessions: 1, grantAbsentOnArchiveRequest: true,
      signedOut: true, signedOutImportRejected: true,
    }) + '\n')
  } catch (error) {
    fixture?.check()
    throw error
  } finally {
    if (host) await stopHost(host)
    if (fixture) await fixture.close()
    await rm(directory, { recursive: true, force: true })
  }
}

main().catch((error) => {
  process.stderr.write(`Official account smoke failed: ${error.message}\n`)
  process.exitCode = 1
})
