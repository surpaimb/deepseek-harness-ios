import { createHash, generateKeyPairSync, sign } from 'node:crypto';
import { once } from 'node:events';
import { writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';

const { publicKey, privateKey } = generateKeyPairSync('ed25519');
const rawKey = publicKey.export({ type: 'spki', format: 'der' }).subarray(-32).toString('base64');
let revision = 1;
const workflow = 'report-workflow';
const schema = 'report-schema';
const expiresAt = Math.floor(Date.now() / 1000) + 3600;

function archive(id) {
  const isWorkflow = id === workflow;
  const resources = isWorkflow ? [{ path: 'prompts/report.md', text: 'Explain the data and cite the schema.' }] : [
    { path: 'schemas/report.json', text: JSON.stringify({ revision, type: 'object', properties: { label: { type: 'string' } } }) },
    { path: 'references/fields.csv', text: 'field,type\nlabel,string\n' },
    { path: 'references/example.yaml', text: 'label: Example report\n' },
  ];
  return Buffer.from(JSON.stringify({
    formatVersion: 1, id, version: revision,
    dependencies: isWorkflow ? [{ id: schema, version: revision }] : [],
    skills: [{ markdown: `---\nname: ${id}\ndescription: Review the approved report package.\n---\nUse the approved reference assets.\n`, resources }],
    ...(revision === 3 && isWorkflow ? { scripts: { install: 'synthetic invalid field' } } : {}),
  }));
}

const server = createServer((request, response) => {
  console.log(request.url);
  if (request.url === '/fixture/v2' || request.url === '/fixture/malformed') {
    revision = request.url.endsWith('v2') ? 2 : 3;
    response.writeHead(200).end();
  } else if (request.url === '/catalog.json') {
    const payload = Buffer.from(JSON.stringify({
      formatVersion: 1, revision, expiresAt,
      entries: [workflow, schema].map(id => ({
        id, version: revision, title: id === workflow ? 'Report workflow' : 'Report schema',
        summary: id === workflow ? 'Report guidance and templates.' : 'JSON schema, CSV field map and YAML example.',
        archive: `releases/${id}-${revision}.json`,
        sha256: createHash('sha256').update(archive(id)).digest('hex'),
        dependencies: id === workflow ? [{ id: schema, version: revision }] : [],
      })),
    }));
    response.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({
      payload: payload.toString('base64'), signature: sign(null, payload, privateKey).toString('base64'),
    }));
  } else {
    const id = [workflow, schema].find(id => request.url === `/releases/${id}-${revision}.json`);
    if (id) response.writeHead(200, { 'Content-Type': 'application/json' }).end(archive(id));
    else response.writeHead(404).end();
  }
});
server.listen(0, '127.0.0.1');
await once(server, 'listening');
await writeFile(process.argv[2], `${server.address().port}\n${rawKey}\n`);
