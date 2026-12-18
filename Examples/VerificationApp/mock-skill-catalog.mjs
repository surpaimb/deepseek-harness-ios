import { createHash, generateKeyPairSync, sign } from 'node:crypto';
import { writeFileSync } from 'node:fs';

export function createSkillCatalogFixture(publicKeyFile) {
  const { privateKey, publicKey } = generateKeyPairSync('ed25519');
  writeFileSync(publicKeyFile, Buffer.from(publicKey.export({ format: 'jwk' }).x, 'base64url'));
  const id = 'signed-notes';
  const packageBytes = [1, 2].map(version => Buffer.from(JSON.stringify({
    formatVersion: 1, id, version, skills: [{
      markdown: `---\nname: ${id}\ndescription: Recall a synthetic catalog note.\ndisable-model-invocation: true\nmetadata:\n  version: ${version}\n---\nThe signed simulator note is version ${version}.\n`,
    }],
  })));
  const entry = version => ({
    id, version, title: 'Signed Notes', summary: 'A synthetic skill.',
    archive: `packages/notes-${version}.json`, sha256: createHash('sha256').update(packageBytes[version - 1]).digest('hex'),
  });
  const broken = { ...entry(1), id: 'broken-notes', sha256: '0'.repeat(64) };
  function envelope(revision, entries, expiresAt = Math.floor(Date.now() / 1000) + 600) {
    const payload = Buffer.from(JSON.stringify({ formatVersion: 1, revision, entries, expiresAt }));
    return { payload: payload.toString('base64'), signature: sign(null, payload, privateKey).toString('base64') };
  }
  const first = envelope(1, [entry(1), broken]);
  const second = envelope(2, [entry(2)]);
  let fetches = 0;
  const paths = new Map([
    ['/skill-market/tampered.json', JSON.stringify({ ...second, signature: 'Zm9yZ2Vk' })],
    ['/skill-market/expired.json', JSON.stringify(envelope(1, [entry(1)], 1))],
    ['/skill-market/invalid-path.json', JSON.stringify(envelope(1, [{ ...entry(1), archive: '../notes.json' }]))],
    ['/skill-market/invalid-id.json', JSON.stringify(envelope(1, [{ ...entry(1), id: 'signed--notes' }]))],
    ['/skill-market/packages/notes-1.json', packageBytes[0]],
    ['/skill-market/packages/notes-2.json', packageBytes[1]],
  ]);
  return (request, response) => {
    if (request.method !== 'GET') return false;
    const url = request.url;
    if (url === '/skill-market/redirect.json') {
      response.writeHead(302, { Location: '/skill-market/catalog.json' }).end();
      return true;
    }
    const body = url === '/skill-market/catalog.json'
      ? JSON.stringify(++fetches % 2 === 0 ? second : first) : paths.get(url);
    if (body === undefined) return false;
    response.writeHead(200, { 'Content-Type': 'application/json' }).end(body);
    return true;
  };
}
