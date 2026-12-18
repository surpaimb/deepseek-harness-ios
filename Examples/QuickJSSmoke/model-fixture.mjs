import { createServer } from 'node:http';
import { randomUUID } from 'node:crypto';
import { writeFile } from 'node:fs/promises';
import { once } from 'node:events';

function stream(response, delta, finish_reason) {
  response.writeHead(200, { 'Content-Type': 'text/event-stream' });
  response.end(`data: ${JSON.stringify({
    id: randomUUID(), object: 'chat.completion.chunk', created: 1770000000, model: 'quickjs-fixture',
    choices: [{ index: 0, delta: { role: 'assistant', ...delta }, finish_reason }],
  })}\n\ndata: [DONE]\n\n`);
}

const server = createServer(async (request, response) => {
  try {
    if (request.method !== 'POST' || request.url !== '/v1/chat/completions' ||
        request.headers.authorization !== 'Bearer local-quickjs-fixture') {
      response.writeHead(404).end();
      return;
    }
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const { messages, tools } = JSON.parse(Buffer.concat(chunks));
    const result = messages.at(-1);
    if (result?.role === 'tool') {
      const prompts = messages.filter(message => message.role === 'user').map(message => JSON.stringify(message.content));
      const outcomes = ['denial preserved', 'approved script result', 'revocation preserved', 'upgraded script result'];
      const outcome = outcomes.find(value => prompts.some(text => text.includes(value)));
      if (!outcome) throw new Error('Missing setup for the synthetic plug-in turn');
      if (outcome === 'approved script result' || outcome === 'upgraded script result') {
        const upgraded = outcome === 'upgraded script result';
        const output = JSON.parse(result.content);
        if (output.status !== 'completed' || output.stdout !== (upgraded ? '核验🧪X\n' : 'x🧪验核\n')) {
          throw new Error('Unexpected JavaScript tool output');
        }
        stream(response, { content: upgraded ? 'upgraded script result' : 'approved script result' }, 'stop');
      } else if (outcome === 'revocation preserved') {
        if (!result.content.includes('no longer enabled for this scope')) throw new Error('A revoked plug-in was callable');
        stream(response, { content: 'revocation preserved' }, 'stop');
      } else {
        if (result.content.includes('x🧪验核')) throw new Error('The denied tool executed');
        stream(response, { content: 'denial preserved' }, 'stop');
      }
      return;
    }
    if (!tools?.some(tool => tool.function?.name === 'host_javascript_plugin_reverse')) throw new Error('Host tool missing');
    stream(response, { tool_calls: [{
      index: 0, id: 'quickjs-tool-call', type: 'function',
      function: { name: 'host_javascript_plugin_reverse', arguments: JSON.stringify({ stdin: '核验🧪x' }) },
    }] }, 'tool_calls');
  } catch (error) {
    console.error(error.message);
    response.writeHead(500).end();
  }
});
server.listen(0, '127.0.0.1');
await once(server, 'listening');
await writeFile(process.argv[2], String(server.address().port));
