import { createHash } from 'node:crypto';
import { mkdir, readFile, readdir, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { build } from 'esbuild';

const destination = process.argv[2];
if (!destination) throw new Error('Expected an output directory');
const licenses = join(destination, 'Licenses');
await mkdir(licenses, { recursive: true });

const packages = new Set();
const outputs = {};
for (const [entry, filename, globalName] of [
  ['compiler.mjs', 'compiler.js', 'DSHMiniAppTransform'],
  ['react-runtime.mjs', 'react.js', 'DSHMiniAppLibraries'],
]) {
  const { metafile } = await build({
    entryPoints: [entry], outfile: join(destination, filename), globalName,
    bundle: true, minify: true, format: 'iife', target: 'safari15',
    platform: 'browser', legalComments: 'eof', metafile: true,
    define: { 'process.env.NODE_ENV': '"production"' },
  });
  const output = join(destination, filename);
  if (filename === 'react.js') {
    // This file also ships inside standalone compiled Mini App archives.
    const notices = [];
    for (const name of ['react', 'react-dom', 'scheduler']) {
      const license = await readFile(join('node_modules', name, 'LICENSE'), 'utf8');
      notices.push(`${name}\n${license.trim()}`);
    }
    const data = await readFile(output, 'utf8');
    await writeFile(output, `${data}\n/*!\n${notices.join('\n\n').replaceAll('*/', '* /')}\n*/\n`);
  }
  const data = await readFile(output);
  outputs[filename] = { sha256: createHash('sha256').update(data).digest('hex'), bytes: data.length };
  for (const input of Object.keys(metafile.inputs)) {
    if (input.startsWith('node_modules/')) {
      const parts = input.split('/');
      const index = parts.lastIndexOf('node_modules') + 1;
      packages.add(parts.slice(0, index + (parts[index].startsWith('@') ? 2 : 1)).join('/'));
    }
  }
}

const notices = [];
for (const path of [...packages].sort()) {
  const { name, version, license } = JSON.parse(await readFile(join(path, 'package.json'), 'utf8'));
  const files = (await readdir(path)).filter(file => /^(?:licen[cs]e|notice|copying)(?:\..*)?$/iu.test(file)).sort();
  const subdirectory = name.replace(/^@/, '').replaceAll('/', '__') + '@' + version;
  for (const file of files) {
    const target = join(licenses, subdirectory, file);
    await mkdir(dirname(target), { recursive: true });
    await writeFile(target, await readFile(join(path, file)));
  }
  notices.push({ name, version, license, files: files.map(file => `Licenses/${subdirectory}/${file}`) });
}
await writeFile(join(destination, 'bundle.json'), JSON.stringify({ outputs, packages: notices }, null, 2) + '\n');
console.log(JSON.stringify(outputs, null, 2));
