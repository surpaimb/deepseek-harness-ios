import assert from 'node:assert/strict';
import { test } from 'node:test';
import { previewMcpConfiguration } from '../mcp-configuration.mjs';

test('Codex MCP preview normalizes HTTPS and reports desktop-only or disabled candidates', () => {
  const preview = previewMcpConfiguration({ format: 'codex', text: `
[mcp_servers."可用服务器"]
url = "HTTPS://TOOLS.EXAMPLE.TEST:443/folder/../mcp"
bearer_token_env_var = "FIXTURE_ONLY_BEARER"
[mcp_servers."可用服务器".http_headers]
Authorization = "Bearer fixture-not-an-account"

[mcp_servers.desktop]
command = "/fixtures/never-start"
args = ["--no"]
url = "https://tools.example.test/ignored"
[mcp_servers.desktop.env]
SECRET = "fixture-do-not-return"

[mcp_servers.off]
url = "https://tools.example.test/mcp"
enabled = false

[mcp_servers.remote]
url = "https://tools.example.test/mcp"
environment_id = "somewhere"

[mcp_servers.query]
url = "https://tools.example.test/mcp?token=fixture-query"

[mcp_servers.template]
url = "https://tools.example.test/\${FIXTURE_PATH}"
` });
  assert.deepEqual(preview, [
    { name: '可用服务器', status: 'available', endpoint: 'https://tools.example.test/mcp' },
    { name: 'desktop', status: 'desktopProcess' },
    { name: 'off', status: 'disabled' },
    { name: 'remote', status: 'externalEnvironment' },
    { name: 'query', status: 'urlRequiresManualConfiguration' },
    { name: 'template', status: 'invalidEndpoint' },
  ]);
});

test('Claude Code MCP preview distinguishes explicitly typed HTTP, legacy SSE and project entries', () => {
  const text = JSON.stringify({
    mcpServers: {
      team: { type: 'http', url: 'https://team.example.test/mcp', headers: { Authorization: 'fixture' } },
      sse: { type: 'sse', url: 'https://team.example.test/sse' },
      unspecified: { url: 'https://team.example.test/mcp' },
      insecure: { type: 'http', url: 'http://localhost:4567' },
      userInfo: { type: 'http', url: 'https://token:fixture-password@team.example.test/mcp' },
      malformed: { type: 'http', command: 17, url: 'https://team.example.test/mcp' },
    },
    projects: {
      '/fixture/empty-project': null,
      '/fixture/project': {
        mcpServers: {
          team: { type: 'streamable-http', url: 'https://team.example.test/project' },
          off: { command: 'never-start' },
        },
        disabledMcpServers: ['off'],
      },
    },
  });
  assert.deepEqual(previewMcpConfiguration({ format: 'claudeCode', text }), [
    { name: 'team', status: 'available', endpoint: 'https://team.example.test/mcp' },
    { name: 'sse', status: 'unsupportedTransport' },
    { name: 'unspecified', status: 'invalidEntry' },
    { name: 'insecure', status: 'invalidEndpoint' },
    { name: 'userInfo', status: 'invalidEndpoint' },
    { name: 'malformed', status: 'invalidEntry' },
    { name: 'team', project: '/fixture/project', status: 'available', endpoint: 'https://team.example.test/project' },
    { name: 'off', project: '/fixture/project', status: 'disabled' },
  ]);
});

test('malformed MCP configuration diagnostics contain no source text', () => {
  const secret = 'fixture-must-not-appear-in-errors';
  assert.deepEqual(previewMcpConfiguration({ format: 'claudeCode', text: '\uFEFF{}' }), []);
  for (const [format, text, expected] of [
    ['codex', `[mcp_servers.\n${secret}`, 'Cannot parse the selected MCP configuration'],
    ['claudeCode', `{"headers": "${secret}"`, 'Cannot parse the selected MCP configuration'],
    ['claudeCode', '{"mcpServers": []}', 'Invalid MCP configuration structure'],
    ['codex', 'mcp_servers = 7', 'Invalid MCP configuration structure'],
    ['codex', 'x'.repeat(2 * 1024 * 1024 + 1), 'MCP configuration must be UTF-8 text of at most 2 MiB'],
  ]) assert.throws(() => previewMcpConfiguration({ format, text }), { message: expected });
});
