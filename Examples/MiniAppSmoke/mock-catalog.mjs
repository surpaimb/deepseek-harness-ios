import { createHash, generateKeyPairSync, sign } from 'node:crypto';
import { createServer } from 'node:http';

const { privateKey, publicKey } = generateKeyPairSync('ed25519');
const signingKey = publicKey.export({ format: 'der', type: 'spki' }).subarray(-32).toString('base64');
const id = 'catalog-counter';
const origin = 'https://mini-apps.example';
const variants = new Set(['initial', 'tampered', 'upgrade', 'older', 'conflicting', 'invalid-signature', 'expired', 'invalid-link', 'retired']);
let variant = 'initial';

function archive(version, name = 'Catalog Counter') {
  const manifest = { id, name, version, entryPoint: 'index.html' };
  const html = `<h1 id="title">Catalog version ${version}</h1><script src="./main.js"></script>`;
  const script = `document.body.dataset.ready = 'yes'; fetch('http://127.0.0.1:${server.address().port}/catalog-escape').catch(() => {});`;
  const assets = { 'index.html': Buffer.from(html).toString('base64'), 'main.js': Buffer.from(script).toString('base64') };
  return { manifest, bytes: Buffer.from(JSON.stringify({ formatVersion: 1, manifest, assets })) };
}

function catalog() {
  const version = ['initial', 'tampered', 'older'].includes(variant) ? 1 : 2;
  const { manifest, bytes } = archive(version, variant === 'conflicting' ? 'Changed in place' : undefined);
  const listing = { manifest, summary: 'A signed local counter fixture.', minimumAge: 13,
    universalLink: `${variant === 'invalid-link' ? 'https://different.example' : origin}/dsh-mini-apps/${id}`,
    archive: `packages/${version}.json`, sha256: createHash('sha256').update(bytes).digest('hex') };
  const revision = ['expired', 'invalid-link', 'retired'].includes(variant) ? 3 : version;
  const expiresAt = 4_102_444_800;
  const payload = Buffer.from(JSON.stringify({ kind: 'dsh-mini-app-catalog', formatVersion: 1, revision,
    expiresAt: variant === 'expired' ? 1 : expiresAt, entries: variant === 'retired' ? [] : [listing] }));
  const signature = variant === 'invalid-signature' ? Buffer.alloc(64) : sign(null, payload, privateKey);
  return { payload: payload.toString('base64'), signature: signature.toString('base64') };
}

const server = createServer((request, response) => {
  const path = new URL(request.url, 'http://localhost').pathname;
  console.log(`${request.method} ${path}`);
  if (request.method === 'GET' && path === '/baseline') {
    response.writeHead(200, { 'Content-Type': 'text/plain' }).end('baseline');
  } else if (request.method === 'POST' && path.startsWith('/mode/') && variants.has(path.slice(6))) {
    variant = path.slice(6);
    response.writeHead(204).end();
  } else if (request.method === 'GET' && path === '/catalog/mini-apps.json') {
    response.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify(catalog()));
  } else if (request.method === 'GET' && path === '/catalog/redirect.json') {
    response.writeHead(302, { Location: '/catalog/redirect-target.json' }).end();
  } else if (request.method === 'GET' && /^\/catalog\/packages\/[12]\.json$/.test(path)) {
    const version = Number(path.split('/').at(-1)[0]);
    const selected = archive(version, variant === 'tampered' ? 'Replaced archive' : undefined);
    response.writeHead(200, { 'Content-Type': 'application/json' }).end(selected.bytes);
  } else {
    response.writeHead(404).end();
  }
});

server.listen(0, '127.0.0.1', () => console.log(`${server.address().port} ${signingKey}`));
