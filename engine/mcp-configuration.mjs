import { parse as parseTOML } from 'smol-toml';
import { canonicalEndpoint } from './acp-mcp.mjs';

const maximumBytes = 2 * 1024 * 1024;
const remoteTransports = new Set(['http', 'streamable-http']);

function isTable(value) {
  return value != null && typeof value === 'object' &&
    (Object.getPrototypeOf(value) === Object.prototype || Object.getPrototypeOf(value) === null);
}

function tableEntries(value) {
  if (value == null) return [];
  if (!isTable(value)) throw new Error('Invalid MCP configuration structure');
  return Object.entries(value);
}

function endpointStatus(url) {
  if (typeof url !== 'string' || !url) return { status: 'invalidEntry' };
  if (url.includes('${')) return { status: 'invalidEndpoint' };
  try {
    const endpoint = canonicalEndpoint(url);
    // Desktop config URLs can embed credentials in query parameters. Leave
    // query-bearing endpoints for explicit configuration on this device.
    if (endpoint.includes('?')) return { status: 'urlRequiresManualConfiguration' };
    return { status: 'available', endpoint };
  } catch {
    return { status: 'invalidEndpoint' };
  }
}

function codexStatus(entry) {
  if (entry.enabled === false) return { status: 'disabled' };
  if (Object.hasOwn(entry, 'enabled') && typeof entry.enabled !== 'boolean') return { status: 'invalidEntry' };
  if (entry.environment_id !== undefined && entry.environment_id !== 'local') {
    return { status: typeof entry.environment_id === 'string' ? 'externalEnvironment' : 'invalidEntry' };
  }
  if (Object.hasOwn(entry, 'command')) {
    return { status: typeof entry.command === 'string' && entry.command.trim() ? 'desktopProcess' : 'invalidEntry' };
  }
  return endpointStatus(entry.url);
}

function claudeStatus(entry) {
  const transport = Object.hasOwn(entry, 'type') ? entry.type : 'stdio';
  if (typeof transport !== 'string') return { status: 'invalidEntry' };
  if (transport !== 'stdio' && !remoteTransports.has(transport)) return { status: 'unsupportedTransport' };
  if (['command', 'url'].some(key => Object.hasOwn(entry, key) && typeof entry[key] !== 'string')) {
    return { status: 'invalidEntry' };
  }
  if (transport === 'stdio') {
    const args = entry.args === undefined ? [] : entry.args;
    const valid = entry.command?.trim() && Array.isArray(args) && args.every(argument => typeof argument === 'string');
    return { status: valid ? 'desktopProcess' : 'invalidEntry' };
  }
  return endpointStatus(entry.url);
}

function candidate(name, entry, parseStatus, project, disabled = false) {
  const label = name.replace(/[\x00-\x1f\x7f]/g, '\uFFFD');
  const scope = project === undefined ? { name: label } : { name: label, project };
  if (!name.trim() || label !== name || !isTable(entry)) return { ...scope, status: 'invalidEntry' };
  return { ...scope, ...(disabled ? { status: 'disabled' } : parseStatus(entry)) };
}

/** Preview user-supplied text without registering routes or returning desktop credentials. */
export function previewMcpConfiguration({ format, text }) {
  if (format !== 'codex' && format !== 'claudeCode') throw new Error('Unsupported MCP configuration format');
  if (typeof text !== 'string' || Buffer.byteLength(text, 'utf8') > maximumBytes) {
    throw new Error('MCP configuration must be UTF-8 text of at most 2 MiB');
  }
  let document;
  try {
    const source = text.replace(/^\uFEFF/, '');
    document = format === 'codex' ? parseTOML(source) : JSON.parse(source);
  } catch {
    // TOML parser details may contain parts of the source line.
    throw new Error('Cannot parse the selected MCP configuration');
  }
  if (!isTable(document)) throw new Error('Invalid MCP configuration structure');
  if (format === 'codex') {
    return tableEntries(document.mcp_servers).map(([name, entry]) => candidate(name, entry, codexStatus));
  }
  const user = tableEntries(document.mcpServers).map(([name, entry]) => candidate(name, entry, claudeStatus));
  const projects = tableEntries(document.projects).flatMap(([project, settings]) => {
    if (settings == null) return [];
    if (!isTable(settings)) throw new Error('Invalid MCP configuration structure');
    const disabled = new Set(Array.isArray(settings.disabledMcpServers) ? settings.disabledMcpServers : []);
    return tableEntries(settings.mcpServers)
      .map(([name, entry]) => candidate(name, entry, claudeStatus, project, disabled.has(name)));
  });
  return [...user, ...projects];
}
