import { createHash, randomUUID } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { cp, lstat, mkdir, readFile, realpath, rename, rm, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import { dirname, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const repo = fileURLToPath(new URL('../', import.meta.url));
const review = join(repo, 'tooling', 'bundled-mcp');
const packageID = '@modelcontextprotocol/server';
const serverVersion = '2.2.0';
const serverDigest = 'qFnltjus6Gk8Lx6J1w2RXmr3YPN22MNT6qD6zjAkaiWIlFIFxWClz0rXHNuJF/KSUyn5YGhkSvXkWDbQHVLFEQ==';
// Unmodified @deepseek-ai/dsh-mcp-client@0.3.0-rc.2 lib/index.js.
const clientDigest = '2b75e7f32dd32674cc634eaadd62d51a2686c38eafc5cf9504089472cb39cd5b';
const limit = 4 * 1024 * 1024;
const digest = (algorithm, value, encoding) => createHash(algorithm).update(value).digest(encoding);

async function serverArchive() {
  const cache = resolve(process.env.DSH_BUNDLED_MCP_CACHE ?? join(repo, '.artifacts', 'bundled-mcp-cache'));
  const path = join(cache, `modelcontextprotocol-server-${serverVersion}.tgz`);
  let data;
  let download = false;
  try {
    const info = await lstat(path);
    if (!info.isFile() || info.size > limit) throw new Error('Invalid cached MCP SDK archive');
    data = await readFile(path);
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
    if (process.env.DSH_BUNDLED_MCP_OFFLINE === '1') throw new Error('The reviewed MCP SDK cache is missing');
    const response = await fetch(`https://registry.npmjs.org/${packageID}/-/server-${serverVersion}.tgz`, {
      redirect: 'error', signal: AbortSignal.timeout(35_000),
    });
    if (!response.ok) throw new Error(`Could not obtain the approved MCP SDK: HTTP ${response.status}`);
    const chunks = [];
    let bytes = 0;
    for await (const chunk of response.body) {
      bytes += chunk.length;
      if (bytes > limit) throw new Error('The MCP SDK archive exceeds its build limit');
      chunks.push(chunk);
    }
    data = Buffer.concat(chunks);
    download = true;
  }
  if (data.length > limit || digest('sha512', data, 'base64') !== serverDigest) throw new Error('The approved MCP SDK SHA-512 did not match');
  if (download) {
    await mkdir(cache, { recursive: true, mode: 0o700 });
    const temporary = `${path}.${randomUUID()}.tmp`;
    try {
      await writeFile(temporary, data, { flag: 'wx', mode: 0o600 });
      await rename(temporary, path);
    } finally { await rm(temporary, { force: true }); }
  }
  return data;
}

function patchedClient(source, importPath) {
  if (digest('sha256', source, 'hex') !== clientDigest) throw new Error('The pinned DSH MCP-client transport changed');
  const spawnImport = 'import { StdioClientTransport } from "@modelcontextprotocol/client/stdio";';
  const desktopStdio = `case "stdio": return new StdioClientTransport({
			command: config.command,
			args: config.args,
			env: buildChildEnv(config.env),
			cwd: config.cwd
		});`;
  if (!source.includes(spawnImport) || !source.includes(desktopStdio)) throw new Error('The DSH stdio factory could not be located');
  return source.replace(spawnImport, `import { createBundledMcpTransport } from ${JSON.stringify(importPath)};`)
    .replace(desktopStdio, 'case "stdio": return createBundledMcpTransport(config);');
}

async function copyDependency(path, name, versions, destination) {
  const metadata = JSON.parse(await readFile(join(path, 'package.json'), 'utf8'));
  if (metadata.name !== name || !versions.includes(metadata.version) || metadata.license !== 'MIT') {
    throw new Error(`Unexpected version or license for the installed ${name}`);
  }
  await cp(path, join(destination, name), { recursive: true, errorOnExist: true, force: false });
}

async function stage(engine) {
  const destination = join(engine, 'MCPStdio');
  const { programs, format } = JSON.parse(await readFile(join(review, 'catalog.json'), 'utf8'));
  const fromEngine = createRequire(join(engine, 'package.json'));
  const fromAcp = createRequire(fromEngine.resolve('@deepseek-ai/dsh-acp'));
  const client = await realpath(fromAcp.resolve('@deepseek-ai/dsh-mcp-client'));
  if (relative(engine, client).startsWith('..')) throw new Error('The patched DSH client must be owned by this Engine');
  const fromClient = createRequire(client);
  const fromSDK = createRequire(fromClient.resolve('@modelcontextprotocol/client'));
  const coreEntry = fromSDK.resolve('@modelcontextprotocol/core');
  const core = dirname(dirname(coreEntry));
  const zod = dirname(createRequire(coreEntry).resolve('zod'));
  const importPath = relative(dirname(client), join(engine, 'execution', 'bundled-mcp.mjs'));
  const patched = patchedClient(await readFile(client, 'utf8'), importPath);
  const archive = await serverArchive();
  await mkdir(destination, { mode: 0o700 });
  try {
    const nodeModules = join(destination, 'node_modules');
    const sdk = join(nodeModules, packageID);
    await mkdir(join(sdk, 'dist'), { recursive: true });
    const entries = execFileSync('tar', ['-tzf', '-'], { input: archive, maxBuffer: limit, encoding: 'utf8' });
    const files = ['package.json', 'LICENSE', ...entries.split('\n').flatMap(entry => {
      const match = /^package\/(dist\/[a-zA-Z0-9_-]+\.mjs)$/.exec(entry);
      return match ? [match[1]] : [];
    })];
    for (const name of files) {
      const file = execFileSync('tar', ['-xOf', '-', `package/${name}`], { input: archive, maxBuffer: limit });
      await writeFile(join(sdk, name), file, { flag: 'wx' });
    }
    const metadata = JSON.parse(await readFile(join(sdk, 'package.json'), 'utf8'));
    if (metadata.name !== packageID || metadata.version !== serverVersion || metadata.license !== 'MIT') throw new Error('Incorrect MCP Server SDK metadata');
    await copyDependency(core, '@modelcontextprotocol/core', [serverVersion], nodeModules);
    // The pnpm lock uses 4.6.6. The npm lock resolves Core's Zod to 4.6.7.
    await copyDependency(zod, 'zod', ['4.6.6', '4.6.7'], nodeModules);
    await mkdir(join(destination, 'programs'));
    for (const program of programs) {
      if (!/^[a-z0-9][a-z0-9-]{0,31}$/.test(program.id)) throw new Error('Incorrect app-bundled MCP program ID');
      const name = `${program.id}.mjs`;
      const source = await readFile(join(review, name));
      if (source.length > 32 * 1024 || digest('sha256', source, 'hex') !== program.sha256) throw new Error(`Incorrect digest for ${program.id}`);
      await writeFile(join(destination, 'programs', name), source, { flag: 'wx' });
    }
    await writeFile(join(destination, 'manifest.json'), JSON.stringify({ format, programs }) + '\n', { flag: 'wx' });
    // pnpm may hardlink the installed file. Replace the inode instead of editing the store.
    const temporary = `${client}.${randomUUID()}.tmp`;
    try {
      await writeFile(temporary, patched, { flag: 'wx' });
      await rename(temporary, client);
    } finally { await rm(temporary, { force: true }); }
    console.log(`Staged reviewed MCP server SDK ${serverVersion} and patched the pinned DSH stdio factory`);
  } catch (error) {
    await rm(destination, { recursive: true, force: true });
    throw error;
  }
}

if (process.argv.length !== 3) throw new Error('Usage: node stage-ios-bundled-mcp.mjs <staged-engine-directory>');
await stage(await realpath(resolve(process.argv[2])));
