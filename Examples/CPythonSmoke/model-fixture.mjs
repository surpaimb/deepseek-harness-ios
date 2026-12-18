import { createServer } from 'node:http';
import { randomUUID } from 'node:crypto';
import { writeFile } from 'node:fs/promises';
import { once } from 'node:events';

const readyFile = process.argv[2];
const input = '独立独立核验';

function stream(response, delta, reason) {
  response.writeHead(200, { 'Content-Type': 'text/event-stream' });
  const data = {
    id: randomUUID(), object: 'chat.completion.chunk',
    created: 1770000000, model: 'python-fixture',
    choices: [{ index: 0, delta: { role: 'assistant', ...delta }, finish_reason: reason }],
  };
  response.end(`data: ${JSON.stringify(data)}\n\ndata: [DONE]\n\n`);
}

const server = createServer(async (request, response) => {
  try {
    if (request.method !== 'POST' || request.url !== '/v1/chat/completions' ||
        request.headers.authorization !== 'Bearer local-python-fixture') {
      response.writeHead(404).end();
      return;
    }
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const { messages, tools } = JSON.parse(Buffer.concat(chunks));
    const latest = messages.at(-1);
    const user = messages.find(message => message.role === 'user');
    const idna = JSON.stringify(user?.content ?? '').includes('installed idna');
    if (latest?.role === 'tool') {
      const approved = JSON.stringify(user?.content ?? '').includes(idna ? 'approve installed idna' : 'approve python fixture');
      if (approved) {
        if (idna) {
          if (!JSON.stringify(latest.content).includes('xn--fsqu00a.xn--0zwm56d')) throw new Error('Unexpected installed IDNA result');
          stream(response, { content: 'approved IDNA result received' }, 'stop');
          return;
        }
        const output = JSON.parse(latest.content);
        const result = JSON.parse(output.stdout);
        const counts = result.characterCounts;
        if (output.status !== 'exited' || output.exitCode !== 0 || output.stderr !== 'python fixture stderr\n' ||
            counts['独'] !== 2 || counts['验'] !== 1 || result.terminalWidth !== 12 ||
            result.wheelVersion !== '0.2.14' || !result.bundledWheelLoaded) throw new Error('Unexpected CPython tool result');
        stream(response, { content: 'approved CPython result received' }, 'stop');
      } else {
        if (JSON.stringify(latest.content).includes(idna ? 'xn--fsqu00a' : 'characterCounts')) throw new Error('The denied tool executed');
        stream(response, { content: 'denial preserved' }, 'stop');
      }
      return;
    }
    const toolName = idna ? 'host_python_idna' : 'host_python_counter';
    if (!tools?.some(tool => tool.function?.name === toolName)) throw new Error('Required host tool missing');
    stream(response, { tool_calls: [{
      index: 0, id: 'python-fixture-call', type: 'function',
      function: { name: toolName, arguments: JSON.stringify(idna ? { domain: '例子.测试' } : { stdin: input }) },
    }] }, 'tool_calls');
  } catch (error) {
    console.error(error.message);
    response.writeHead(500).end();
  }
});
server.listen(0, '127.0.0.1');
await once(server, 'listening');
await writeFile(readyFile, String(server.address().port));
