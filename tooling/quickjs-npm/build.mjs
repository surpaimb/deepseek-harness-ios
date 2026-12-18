import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { constants } from 'node:fs';
import { open, readFile, writeFile } from 'node:fs/promises';
import { posix } from 'node:path';

const reviewed = new Map([['diff', 'diff-9.0.0.json'], ['semver', 'semver-7.8.6.json']]);
const sourceLimit = 64 * 1024;
const jsPath = /^(?:[A-Za-z0-9_-]+\/)*[A-Za-z0-9_.-]+\.js$/u;
const identifier = /^[a-z][a-zA-Z0-9_]*$/u;
const utf8 = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });

async function readLockedArchive(path, lock) {
  const file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const info = await file.stat();
    if (!info.isFile() || info.size !== lock.archiveBytes) throw new Error(`Choose the exact locked ${lock.name} npm archive.`);
    const buffer = Buffer.alloc(lock.archiveBytes + 1);
    let length = 0;
    while (length < buffer.length) {
      const { bytesRead } = await file.read(buffer, length, buffer.length - length, null);
      if (!bytesRead) break;
      length += bytesRead;
    }
    const archive = buffer.subarray(0, length);
    const integrity = `sha512-${createHash('sha512').update(archive).digest('base64')}`;
    if (length !== lock.archiveBytes || integrity !== lock.integrity) throw new Error('The npm archive does not match its pinned SHA-512.');
    return archive;
  } finally { await file.close(); }
}

function member(archive, name) {
  // Only selected immutable members are read after validating the digest of the published .tgz.
  return execFileSync('tar', ['-xOf', '-', `package/${name}`], { input: archive, maxBuffer: sourceLimit });
}

function checkedText(archive, name, expectedSHA256) {
  const bytes = member(archive, name);
  if (createHash('sha256').update(bytes).digest('hex') !== expectedSHA256) {
    throw new Error(`The reviewed npm file ${name} did not match its SHA-256.`);
  }
  return utf8.decode(bytes);
}

function umd(archive, lock) {
  if (!jsPath.test(lock.entry)) throw new Error('Invalid approved UMD entry path.');
  // The published UMD factory selects its CommonJS export without a module loader or require().
  return `const ${lock.binding} = (() => {\nconst module = { exports: {} };\nconst exports = module.exports;\n` +
    `${checkedText(archive, lock.entry, lock.entrySHA256)}\nreturn module.exports;\n})();\n`;
}

function commonJS(archive, lock) {
  const paths = Object.keys(lock.modules).sort();
  if (!paths.length || paths.length > 64 || paths.some(path => !jsPath.test(path))) throw new Error('Invalid reviewed CommonJS module paths.');
  const index = new Map(paths.map((path, id) => [path, id]));
  const imports = paths.map(path => {
    const dependencies = lock.modules[path].requires;
    if (!Array.isArray(dependencies) || new Set(dependencies).size !== dependencies.length) {
      throw new Error('Invalid reviewed CommonJS imports.');
    }
    return Object.fromEntries(dependencies.map(specifier => {
      if (typeof specifier !== 'string' || !/^(?:\.\.?\/)[A-Za-z0-9_./-]+$/u.test(specifier)) {
        throw new Error('Reviewed CommonJS imports must be package-relative.');
      }
      const target = posix.normalize(posix.join(posix.dirname(path), specifier));
      const targetID = index.get(target.endsWith('.js') ? target : `${target}.js`);
      if (targetID === undefined) throw new Error('A reviewed CommonJS import leaves the locked module closure.');
      return [specifier, targetID];
    }));
  });
  const api = Object.entries(lock.exports).map(([name, path]) => {
    const id = index.get(path);
    if (!identifier.test(name) || id === undefined) throw new Error('An approved export is outside the locked module closure.');
    return [name, id];
  });
  const required = new Set(api.map(([, id]) => id));
  // Set iteration visits additions, so cycles and shared dependencies are handled once.
  for (const id of required) for (const dependency of Object.values(imports[id])) required.add(dependency);
  if (required.size !== paths.length) throw new Error('The lock includes an unreachable CommonJS file.');
  const preload = (lock.preload ?? []).map(path => index.get(path));
  if (new Set(preload).size !== preload.length || preload.some(id => !required.has(id))) {
    throw new Error('A CommonJS preload is outside the locked module closure.');
  }

  const modules = paths.map(path => `function(module,exports,require){\n${checkedText(archive, path, lock.modules[path].sha256)}\n}`);
  return `const factories=[${modules.join(',\n')}];\nconst imports=${JSON.stringify(imports)};\nconst cache=[];\n` +
    'function load(i){if(cache[i])return cache[i].exports;const m=cache[i]={exports:{}};' +
    'try{factories[i].call(m.exports,m,m.exports,s=>{if(!Object.hasOwn(imports[i],s))throw Error("Unavailable import");' +
    'return load(imports[i][s])});return m.exports}catch(error){delete cache[i];throw error}}\n' +
    preload.map(id => `load(${id});\n`).join('') +
    `const ${lock.binding}={${api.map(([name, id]) => `${name}:load(${id})`).join(',')}};\n`;
}

async function build(name, archivePath, outputPath) {
  const lock = JSON.parse(await readFile(new URL(reviewed.get(name), import.meta.url), 'utf8'));
  if (lock.name !== name || !['umd', 'commonjs'].includes(lock.bundleType) || !identifier.test(lock.binding) ||
      !/^[a-zA-Z0-9_-]+\.js$/u.test(lock.adapter) || !Number.isSafeInteger(lock.archiveBytes) ||
      !(lock.archiveBytes > 0 && lock.archiveBytes <= 1024 * 1024)) throw new Error('Invalid reviewed npm release lock.');
  const archive = await readLockedArchive(archivePath, lock);
  const metadata = JSON.parse(member(archive, 'package.json'));
  const dependencyFields = ['dependencies', 'optionalDependencies', 'peerDependencies', 'bundledDependencies', 'bundleDependencies'];
  if (metadata.name !== lock.name || metadata.version !== lock.version || metadata.license !== lock.license ||
      Object.entries(lock.publishedEntry).some(([field, value]) => metadata[field] !== value) ||
      (lock.bundleType === 'commonjs' && metadata.type && metadata.type !== 'commonjs') ||
      dependencyFields.some(field => Object.keys(metadata[field] ?? {}).length)) {
    throw new Error('The npm release does not match the reviewed identity, format, and dependency closure.');
  }
  const license = checkedText(archive, 'LICENSE', lock.licenseSHA256);
  if (license.includes('*/')) throw new Error('The reviewed npm license cannot be embedded as a comment.');
  const bundle = lock.bundleType === 'umd' ? umd(archive, lock) : commonJS(archive, lock);
  const provenance = lock.bundleType === 'umd' ? `${lock.entry}, SHA-256 ${lock.entrySHA256}` : `SHA-512 ${lock.integrity.slice(7)}`;
  const adapter = await readFile(new URL(lock.adapter, import.meta.url), 'utf8');
  const source = `/* npm ${lock.name}@${lock.version}, ${provenance}\n${license}*/\n(() => {\n${bundle}${adapter}\n})();\n`;
  if (Buffer.byteLength(source) > sourceLimit) throw new Error('The generated source exceeds the QuickJS program limit.');
  const packageData = { formatVersion: 1, id: lock.pluginId, version: lock.version, description: lock.description, source };
  await writeFile(outputPath, JSON.stringify(packageData) + '\n', { flag: 'wx' });
  process.stdout.write(`Prepared QuickJS plug-in ${packageData.id}@${lock.version}.\n`);
}

export async function run(args, defaultRelease) {
  const [name, archive, output] = defaultRelease ? [defaultRelease, ...args] : args;
  try {
    if (args.length !== (defaultRelease ? 2 : 3) || !reviewed.has(name) || !archive || !output?.endsWith('.json')) {
      throw new Error(defaultRelease ? 'Usage: node scripts/build-quickjs-npm-diff.mjs <diff-9.0.0.tgz> <new-plugin.json>' :
        'Usage: node scripts/build-quickjs-npm.mjs <diff|semver> <locked-npm-archive.tgz> <new-plugin.json>');
    }
    await build(name, archive, output);
  } catch (error) {
    process.stderr.write(`${error.message}\n`);
    process.exitCode = 1;
  }
}
