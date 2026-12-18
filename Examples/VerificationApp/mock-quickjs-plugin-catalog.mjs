import { createHash, generateKeyPairSync, randomBytes, sign } from 'node:crypto';
import { appendFileSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { startFixture } from './mock-model.mjs';

const [ready, events] = process.argv.slice(2);
if (!ready || !events) throw new Error('Provide fixture readiness and event file paths.');
const { privateKey, publicKey } = generateKeyPairSync('ed25519');
const pluginID = `fixture_${randomBytes(4).toString('hex')}`;
const linkOrigin = 'https://quickjs-catalog.example.invalid';
const description = 'Transforms one line of approved text.';

function archive(id, version, source) {
  return Buffer.from(JSON.stringify({ formatVersion: 1, id, version, description, source }));
}

function release(id, version, path, bytes, minimumAge = 0) {
  return {
    id, version, description, archive: path, bytes: bytes.length, minimumAge,
    sha256: createHash('sha256').update(bytes).digest('hex'), universalLink: `${linkOrigin}/plugins/${id}`,
  };
}

const first = archive(pluginID, '1.0.0', 'print(input.trim());');
const second = archive(pluginID, '1.0.1', 'print(input.trim().toUpperCase());');
const bad = archive('corrupt_fixture', '1.0.0', 'print(input.trim());');
const corrupted = Buffer.from(bad.toString().replace('input.trim()', 'input.fail()'));
const payloads = new Map([
  ['/archives/v1.json', first], ['/archives/v2.json', second], ['/archives/bad.json', corrupted],
]);
const corruptRelease = release('corrupt_fixture', '1.0.0', 'archives/bad.json', bad);
const expiresAt = Math.floor(Date.now() / 1000) + 1_800;
function signedCatalog(revision) {
  const entry = revision === 1 ? release(pluginID, '1.0.0', 'archives/v1.json', first, 13)
    : release(pluginID, '1.0.1', 'archives/v2.json', second, 13);
  const payload = Buffer.from(JSON.stringify({
    kind: 'dsh-quickjs-plugin-catalog', formatVersion: 1, revision, expiresAt, entries: [entry, corruptRelease],
  }));
  return Buffer.from(JSON.stringify({ payload: payload.toString('base64'), signature: sign(null, payload, privateKey).toString('base64') }));
}

let catalogRequests = 0;
const catalogs = [signedCatalog(1), signedCatalog(2)];
const catalogServer = createServer((request, response) => {
  const authenticated = Boolean(request.headers.authorization || request.headers.cookie);
  appendFileSync(events, JSON.stringify({ path: request.url, authenticated }) + '\n');
  if (request.method !== 'GET' || authenticated) return response.writeHead(400).end();
  let bytes;
  if (request.url === '/catalog.json') {
    catalogRequests += 1;
    bytes = catalogs[catalogRequests === 2 ? 1 : 0];
  } else { bytes = payloads.get(request.url); }
  if (!bytes) return response.writeHead(404).end();
  response.writeHead(200, { 'Content-Type': 'application/json', 'Content-Length': bytes.length }).end(bytes);
});

const model = startFixture(0);
catalogServer.listen(0, '127.0.0.1');
await Promise.all([once(catalogServer, 'listening'), once(model, 'listening')]);
writeFileSync(ready, JSON.stringify({
  pluginID, linkOrigin, signingKey: Buffer.from(publicKey.export({ format: 'jwk' }).x, 'base64url').toString('base64'),
  endpoint: `http://127.0.0.1:${catalogServer.address().port}/catalog.json`,
  modelEndpoint: `http://127.0.0.1:${model.address().port}`,
}));
