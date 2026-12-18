import { createHash, randomUUID } from 'node:crypto';
import { readFile, realpath, rename, rm, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { isAbsolute, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

import { mcpToolLoadingKey } from '../engine/acp-mcp.mjs';

// Unmodified @deepseek-ai/dsh-acp@0.3.0-rc.2 lib/index.js.
const digest = '724a2e3858eb7c89be61f83e2f93d746e8174e5a0304f8501f6ba9d815281289';

export function acpWithMobileMcpLoading(source) {
  if (createHash('sha256').update(source).digest('hex') !== digest) {
    throw new Error('The pinned DSH ACP adapter changed');
  }
  const normalize = 'const serverName = normalizeServerName(server.name);';
  const startup = 'failOnStartupError: true';
  const mount = 'await mountAcpMcpServers(agentCtx, options.mcpServers, options.cwd);';
  const compose = 'async function composeAgent(agentCtx, options)';
  const setup = 'setup: (agentCtx) => composeAgent(agentCtx, options)';
  if (source.split(normalize).length !== 2 || source.split(startup).length !== 3 || source.split(mount).length !== 2
      || source.split(compose).length !== 2 || source.split(setup).length !== 3) {
    throw new Error('The pinned ACP MCP configuration sites could not be located');
  }
  // ACP 1.4 preserves per-server _meta. Admission in runtime.mjs only emits this field for validated declarations.
  // The upstream MCP client owns discovery, model-side load state, and connection disposal.
  const key = JSON.stringify(mcpToolLoadingKey);
  const scopeNotice = `${mount}
	const lazyMcpActive = options.mcpServers.some(server => server._meta?.[${key}] === "on-demand");
	if (!lazyMcpActive) {
		const events = await agent.session.readEvents();
		const priorCatalog = events.some(event => event.type === "system/message" &&
			event.data.message.source.sections?.some(section => /^mcp:[A-Za-z0-9_-]{1,32}:tools$/.test(section.name)));
		if (!priorCatalog) return;
	}
	agentCtx.systemPrompt.section({
		name: "dsh-ios:acp-mcp-authorization",
		order: agentCtx.systemPrompt.getSectionOrder("MCP_SERVERS"),
		interpolate: false,
		text: lazyMcpActive
			? "Use only MCP tools in the current tool list. An earlier on-demand catalog applies only while its loader is present."
			: "Earlier on-demand MCP catalogs no longer apply. Use only MCP tools in the current tool list."
	});`;
  return source
    .replace(normalize, `${normalize}\n\t\tconst toolLoading = server._meta?.[${key}] === "on-demand" ? "on-demand" : "eager";`)
    .replaceAll(startup, `toolLoading,\n\t\t\t\t\t${startup}`)
    .replace(compose, 'async function composeAgent(agentCtx, options, agent)')
    .replaceAll(setup, 'setup: (agentCtx, agent) => composeAgent(agentCtx, options, agent)')
    .replace(mount, scopeNotice)
    + '\nexport const mobileMcpOnDemand = true;\n';
}

async function stage(engine) {
  const fromEngine = createRequire(join(engine, 'package.json'));
  const adapter = await realpath(fromEngine.resolve('@deepseek-ai/dsh-acp'));
  const path = relative(engine, adapter);
  if (!path || isAbsolute(path) || path.startsWith('..')) throw new Error('The ACP adapter must be owned by this Engine');
  const patched = acpWithMobileMcpLoading(await readFile(adapter, 'utf8'));
  const temporary = `${adapter}.${randomUUID()}.tmp`;
  try {
    // A pnpm installation may hardlink files from its content-addressed store.
    await writeFile(temporary, patched, { flag: 'wx' });
    await rename(temporary, adapter);
  } finally { await rm(temporary, { force: true }); }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  if (process.argv.length !== 3) throw new Error('Usage: node stage-ios-acp-mcp.mjs <staged-engine-directory>');
  await stage(await realpath(process.argv[2]));
}
