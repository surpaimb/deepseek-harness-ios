import { McpServer } from '@modelcontextprotocol/server';
import { StdioServerTransport } from '@modelcontextprotocol/server/stdio';
import { z } from 'zod';

const server = new McpServer({ name: 'text-tools', version: '1.0.0' });
server.registerTool('count_text', {
  description: 'Count lines, whitespace-separated words, Unicode code points and UTF-8 bytes in the supplied text.',
  inputSchema: z.object({ text: z.string().max(4096) }).strict(),
  annotations: { readOnlyHint: true, destructiveHint: false, openWorldHint: false },
}, ({ text }) => {
  const value = {
    lines: text.length ? text.split(/\r\n|\r|\n/).length : 0,
    words: text.trim().length ? text.trim().split(/\s+/u).length : 0,
    codePoints: [...text].length,
    bytes: Buffer.byteLength(text, 'utf8'),
  };
  return { content: [{ type: 'text', text: JSON.stringify(value) }] };
});
await server.connect(new StdioServerTransport());
