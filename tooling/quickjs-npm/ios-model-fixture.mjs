import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';

const [ready, release] = process.argv.slice(2);
const plugin = new Map([['diff', 'npm_text_diff'], ['semver', 'npm_semver']]).get(release);
assert.ok(ready && plugin);
const name = `host_javascript_plugin_${plugin}`;
const scenarios = release === 'diff' ? ['denied', 'lines', 'unified', 'apply', 'conflict'] : ['denied', 'range', 'highest', 'prerelease'];
const before = 'title\n旧文\nlast\n';
const after = 'title\n新文\nlast\n';
let patch;

function send(response, delta, finishReason) {
  response.writeHead(200, { 'Content-Type': 'text/event-stream' });
  response.end(`data: ${JSON.stringify({
    id: randomUUID(), object: 'chat.completion.chunk', created: 1770000000, model: 'quickjs-npm-fixture',
    choices: [{ index: 0, delta: { role: 'assistant', ...delta }, finish_reason: finishReason }],
  })}\n\ndata: [DONE]\n\n`);
}

function argumentsFor(scenario) {
  if (release === 'semver') {
    switch (scenario) {
      case 'highest': return { operation: 'maxSatisfying', range: '^1.2', versions: ['1.4.0', '1.9.4', '2.1.0', '2.1.0-beta.1'] };
      case 'prerelease': return { operation: 'satisfies', version: '2.1.0-rc.1', range: '>=2.0.0 <3', includePrerelease: true };
      default: return { operation: 'satisfies', version: '0.2.8', range: '^0.2.3' };
    }
  }
  if (scenario === 'denied' || scenario === 'lines') return { operation: 'lines', before, after };
  if (scenario === 'unified') return { operation: 'unified', before, after };
  assert.ok(patch);
  return { operation: 'apply', before: scenario === 'apply' ? before : 'unrelated\n', patch };
}

function check(scenario, content) {
  if (scenario === 'denied') {
    assert.doesNotMatch(content, /"stdout"/u);
    return;
  }
  const reply = JSON.parse(content);
  assert.equal(reply.status, 'completed');
  assert.equal(reply.stdoutTruncated, false);
  const output = JSON.parse(reply.stdout);
  if (release === 'semver') {
    assert.deepEqual(output, { ok: true, value: scenario === 'highest' ? '1.9.4' : true });
    return;
  }
  switch (scenario) {
    case 'lines':
      assert.equal(output.ok, true);
      assert.equal(output.changes.find(item => item.removed)?.value, '旧文\n');
      assert.equal(output.changes.find(item => item.added)?.value, '新文\n');
      break;
    case 'unified':
      assert.equal(output.ok, true);
      assert.match(output.patch, /--- before\n\+\+\+ after\n@@ -1,3 \+1,3 @@\n title\n-旧文\n\+新文\n last\n/u);
      patch = output.patch;
      break;
    case 'apply':
      assert.deepEqual(output, { ok: true, text: after });
      break;
    case 'conflict':
      assert.deepEqual(output, { ok: false, error: 'patch_conflict' });
      break;
    default: throw new Error('Unknown local fixture scenario');
  }
}

const server = createServer(async (request, response) => {
  if (request.method !== 'POST' || request.url !== '/v1/chat/completions' ||
      request.headers.authorization !== 'Bearer local-npm-fixture') return response.writeHead(404).end();
  try {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const { messages, tools } = JSON.parse(Buffer.concat(chunks));
    const inputs = messages.filter(message => message.role === 'user').map(message => JSON.stringify(message.content));
    const scenario = scenarios.find(value => inputs.some(input => input.includes(`quickjs npm fixture ${value}`)));
    assert.ok(scenario);
    const last = messages.at(-1);
    if (last?.role === 'tool') {
      check(scenario, last.content);
      console.log(`verified ${scenario}`);
      send(response, { content: `verified ${scenario}` }, 'stop');
    } else {
      assert.ok(tools.some(tool => tool.function?.name === name));
      send(response, { tool_calls: [{ index: 0, id: `npm-${release}-${scenario}`, type: 'function',
        function: { name, arguments: JSON.stringify({ stdin: JSON.stringify(argumentsFor(scenario)) }) } }] }, 'tool_calls');
    }
  } catch (error) {
    console.error(error.message);
    response.writeHead(500).end();
  }
});
server.listen(0, '127.0.0.1');
await once(server, 'listening');
await writeFile(ready, String(server.address().port));
