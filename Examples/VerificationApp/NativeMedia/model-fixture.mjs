import { createServer } from 'node:http';
import { once } from 'node:events';
import { writeFile } from 'node:fs/promises';

const expectedPythonVersion = process.argv[3];
if (!['3.14.10', '3.15.2'].includes(expectedPythonVersion)) {
  throw new Error('Expected a reviewed CPython version for this fixture');
}
const expectedFFmpegVersion = process.argv[4];
if (expectedFFmpegVersion !== undefined && !['9.1', '9.0.2'].includes(expectedFFmpegVersion)) {
  throw new Error('Expected a reviewed FFmpeg version for this fixture');
}

function stream(response, delta, finishReason) {
  response.writeHead(200, { 'Content-Type': 'text/event-stream' });
  const frame = {
    id: 'native-media-fixture', object: 'chat.completion.chunk', created: 1770000000,
    model: 'native-media-fixture',
    choices: [{ index: 0, delta: { role: 'assistant', ...delta }, finish_reason: finishReason }],
  };
  response.end(`data: ${JSON.stringify(frame)}\n\ndata: [DONE]\n\n`);
}

const checks = {
  'deny-python': ['host_workspace_python', 'textStats', value => !value.includes('"CPython"')],
  'allow-python': ['host_workspace_python', 'textStats', value => {
    const { engine, version, summary } = JSON.parse(value);
    return engine === 'CPython' && version === expectedPythonVersion && summary.bytes === 19 && summary.words === 3 &&
      summary.lines === 2 && summary.maxLineDisplayColumns === 9;
  }],
  'allow-json': ['host_workspace_python', 'jsonSummary', value => {
    const { engine, version, summary } = JSON.parse(value);
    return engine === 'CPython' && version === expectedPythonVersion && summary.type === 'object' && summary.entries === 2;
  }],
  'allow-media': ['host_workspace_media', 'audio', value => /^Created media-results\/[A-F0-9-]+\.wav$/.test(value)],
  'allow-ffprobe-version': ['host_workspace_media_command', () => ({ program: 'ffprobe', arguments: ['-version'] }),
    value => {
      const { exitCode, stdout, stderr } = JSON.parse(value);
      return expectedFFmpegVersion !== undefined && exitCode === 0 && stderr === '' &&
        stdout === `ffprobe version ${expectedFFmpegVersion}\n`;
    }],
  'allow-ffprobe-command': ['host_workspace_media_command', path => ({ program: 'ffprobe', arguments: [
    '-v', 'error', '-show_format', '-show_streams', '-of', 'json', path,
  ] }), value => {
    const { exitCode, stdout, stderr } = JSON.parse(value);
    const { format, streams } = JSON.parse(stdout);
    return exitCode === 0 && stderr === '' && format.filename === 'workspace-input' && format.format_name === 'wav' &&
      streams.length === 1 && streams[0].codec_name === 'pcm_s16le' && streams[0].sample_rate === '16000' && streams[0].channels === 1;
  }],
  'deny-ffmpeg-command': ['host_workspace_media_command', path => ({ program: 'ffmpeg', arguments: [
    '-i', path, '-vn', '-ac', '1', '-ar', '16000', '-c:a', 'pcm_s16le', 'media-results/rejected-command.wav',
  ] }), value => /reject|denied/i.test(value) && !value.includes('outputPath')],
  'deny-modified-python': ['host_workspace_python', 'textStats', value => !value.includes('"CPython"')],
  'deny-revoked-media': ['host_workspace_media', 'audio', value => value.includes('Select a supported workspace media file')],
};

const server = createServer(async (request, response) => {
  if (request.method !== 'POST' || request.url !== '/v1/chat/completions' ||
      request.headers.authorization !== 'Bearer local-native-media-fixture') {
    response.writeHead(404).end();
    return;
  }
  try {
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const { messages, tools } = JSON.parse(Buffer.concat(chunks));
    const latest = messages.at(-1);
    const prompt = messages.findLast(message => message.role === 'user' &&
      JSON.stringify(message.content).includes('native-media-fixture '));
    const match = JSON.stringify(prompt?.content).match(/native-media-fixture ([a-z-]+) (attachments\/[A-F0-9-]+\/(?:summary\.(?:txt|json)|tone\.wav))/);
    if (!match) throw new Error('Missing synthetic tool request');
    const [, step, path] = match;
    const [name, operation, validate] = checks[step];
    if (latest?.role === 'tool') {
      if (!validate(latest.content)) throw new Error(`Unexpected tool result ${step}`);
      stream(response, { content: `verified-${step}` }, 'stop');
      return;
    }
    if (!['host_workspace_python', 'host_workspace_media', 'host_workspace_media_command']
      .every(name => tools?.some(tool => tool.function?.name === name))) {
      throw new Error('The Python, FFmpeg, and FFmpeg command tools must share this scope');
    }
    const args = typeof operation === 'function' ? operation(path) : { path, operation };
    stream(response, { tool_calls: [{ index: 0, id: `call-${step}`, type: 'function',
      function: { name, arguments: JSON.stringify(args) },
    }] }, 'tool_calls');
  } catch (error) {
    console.error(error.message);
    response.writeHead(500).end();
  }
});

server.listen(0, '127.0.0.1');
await once(server, 'listening');
await writeFile(process.argv[2], String(server.address().port));
