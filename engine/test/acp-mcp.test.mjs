import assert from 'node:assert/strict';
import { test } from 'node:test';
import { compileAcpMcpPolicy, mcpToolLoadingKey } from '../acp-mcp.mjs';

const endpoint = 'https://tools.example.test/mcp?project=fixture';
const server = (url = endpoint, headers = []) => ({ type: 'http', name: 'Fixture tools', url, headers });

test('ACP MCP is off until the host configures a trusted endpoint', () => {
  const validate = compileAcpMcpPolicy();
  assert.deepEqual(validate(), []);
  assert.deepEqual(validate([]), []);
  assert.throws(() => validate([server()]), /not configured by the host/);
  assert.throws(() => validate({}), /must be an array/);
  assert.throws(() => compileAcpMcpPolicy(endpoint), /must be an array/);
});

test('ACP MCP compares the exact normalized HTTPS endpoint without mutating callers', () => {
  const urls = [endpoint];
  const validate = compileAcpMcpPolicy(urls);
  urls.push('https://elsewhere.example.test/mcp');
  const headers = Object.freeze([Object.freeze({ name: 'Authorization', value: 'Bearer fixture' })]);
  const input = Object.freeze(server('HTTPS://TOOLS.EXAMPLE.TEST:443/root/../mcp?project=fixture', headers));
  const [result] = validate(Object.freeze([input]));
  assert.deepEqual(result, server(endpoint, [{ name: 'Authorization', value: 'Bearer fixture' }]));
  assert.notEqual(result, input);
  assert.notEqual(result.headers, headers);
  assert.notEqual(result.headers[0], headers[0]);
  assert.equal(input.url, 'HTTPS://TOOLS.EXAMPLE.TEST:443/root/../mcp?project=fixture');
  for (const url of [
    'https://elsewhere.example.test/mcp',
    'https://tools.example.test:8443/mcp?project=fixture',
    'https://tools.example.test/mcp',
    'https://tools.example.test/mcp/child?project=fixture',
    'https://tools.example.test/mcp?project=other',
  ]) assert.throws(() => validate([server(url)]), /not configured by the host/);
});

test('ACP MCP rejects unsupported transports and unsafe URLs', () => {
  const validate = compileAcpMcpPolicy([endpoint]);
  for (const bad of [
    null,
    { name: 'stdio', command: '/bin/tool', args: [], env: [] },
    { ...server(), type: 'sse' },
    { ...server(), type: 'acp' },
  ]) assert.throws(() => validate([bad]), /only HTTP transport/);
  for (const url of [
    'http://tools.example.test/mcp',
    'https://some-user:fixture-secret@tools.example.test/mcp',
    'https://@tools.example.test/mcp',
    endpoint + '#',
    endpoint + '#hidden',
    'https:\\tools.example.test/mcp',
    'https:/tools.example.test/mcp',
    ' https://tools.example.test/mcp',
    'https://tools.example.test/\nmcp',
    'https://:',
  ]) {
    assert.throws(() => compileAcpMcpPolicy([url]), /HTTPS URL/);
    assert.throws(() => validate([server(url)]), error =>
      /HTTPS URL/.test(error.message) && !error.message.includes('fixture-secret'));
  }
});

test('ACP MCP enforces ACP header schema and prevents request routing and framing overrides', () => {
  const validate = compileAcpMcpPolicy([endpoint]);
  for (const [headers, expected] of [
    [null, /must be an array/],
    [[{ name: 'Valid-Name', value: 1 }], /string names and values/],
    [[{ name: 'Bad Name', value: 'x' }], /name or value is invalid/],
    [[{ name: 'Valid-Name', value: 'x\r\nHost: other.example.test' }], /name or value is invalid/],
    [[{ name: 'Authorization', value: 'x' }, { name: 'authorization', value: 'y' }], /must be unique/],
    [[{ name: 'hOSt', value: 'other.example.test' }], /routing or framing/],
    [[{ name: 'Content-Length', value: '200' }], /routing or framing/],
    [[{ name: 'MCP-Session-ID', value: 'unrelated-session' }], /MCP protocol fields/],
  ]) assert.throws(() => validate([server(endpoint, headers)]), expected);
  assert.throws(() => validate([{ ...server(), name: 'bad\u0000name' }]), /server name is invalid/);
});

test('on-demand MCP loading preserves only its mode and shares the existing transport policy', () => {
  const reviewed = { id: 'text-tools' };
  const validate = compileAcpMcpPolicy([endpoint], new Map([[reviewed.id, reviewed]]));
  const meta = { [mcpToolLoadingKey]: 'on-demand' };
  const request = { _meta: { ...meta, untrusted: 'discarded' } };
  const stdio = { name: 'reviewed', command: '/dsh-bundled-mcp/text-tools', args: [], env: [] };

  assert.deepEqual(validate([{ ...server(), ...request }, { ...stdio, ...request }]), [
    { ...server(), _meta: meta }, { name: 'reviewed', program: reviewed, _meta: meta },
  ]);
  assert.deepEqual(validate([{ ...server(), _meta: { [mcpToolLoadingKey]: 'eager' } }]), [server()]);
  assert.throws(() => validate([{ ...server(), _meta: { [mcpToolLoadingKey]: 'unexpected' } }]), /Choose eager or on-demand/);
  assert.throws(() => validate([{ ...server('https://other.example.test/mcp'), ...request }]), /not configured/);
  assert.throws(() => validate([{ ...stdio, ...request, args: ['unexpected'] }]), /empty arguments/);
  assert.throws(() => compileAcpMcpPolicy()([{ ...stdio, ...request }]), /not approved/);
});
