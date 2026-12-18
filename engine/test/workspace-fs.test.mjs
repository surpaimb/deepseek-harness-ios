import assert from 'node:assert/strict';
import { link, mkdir, mkdtemp, readFile, realpath, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { Context } from '@deepseek-ai/cordis';
import { workspaceFileSystem } from '../execution/workspace-fs.mjs';

test('confines the stock DSH filesystem and preserves read and atomic edit', async t => {
  const root = await mkdtemp(join(tmpdir(), 'dsh-confined-fs-'));
  const context = new Context();
  t.after(async () => {
    await context.fiber.dispose();
    await rm(root, { recursive: true, force: true });
  });
  const privateDir = join(root, 'private');
  const project = join(root, 'project');
  const secret = join(privateDir, 'secret.txt');
  await mkdir(privateDir);
  await mkdir(project);
  await writeFile(secret, 'private data');
  await writeFile(join(project, 'note.txt'), 'initial\n');
  await link(secret, join(project, 'hard.txt'));
  await symlink(privateDir, join(project, 'linked'), 'junction');
  const workspace = await realpath(project);

  await context.plugin(workspaceFileSystem(() => workspace));
  const fs = context.fs;
  const target = await fs.resolve('/workspace/note.txt');
  assert.equal(await fs.readText(target), 'initial\n');
  const info = await fs.stat(target);
  await fs.editText(target, { oldString: 'initial', newString: 'edited', replaceAll: false }, { version: info.version });
  assert.equal(await readFile(join(workspace, 'note.txt'), 'utf8'), 'edited\n');
  assert.equal(fs.processPathFromHostPath(secret), undefined);
  assert.deepEqual((await fs.listDir(await fs.resolve('.'))).map(entry => entry.name), ['note.txt']);
  for (const filename of ['../private/secret.txt', secret, '/workspace/../private/secret.txt', 'hard.txt', 'linked/secret.txt']) {
    await assert.rejects(fs.resolve(filename), { code: 'FS_PERMISSION_DENIED' }, filename);
  }
  await assert.rejects(fs.readText({ targetKey: secret, displayPath: secret }), { code: 'FS_PERMISSION_DENIED' });
  await assert.rejects(fs.writeText({ targetKey: secret, displayPath: secret }, 'modified'), { code: 'FS_PERMISSION_DENIED' });
  const bytes = Uint8Array.from([0, 128, 255]);
  await fs.writeBytes(await fs.resolve('binary.dat'), bytes);
  assert.deepEqual(await readFile(join(workspace, 'binary.dat')), Buffer.from(bytes));
  const linkTarget = join(workspace, 'linked', 'secret.txt');
  await assert.rejects(fs.writeBytes({ targetKey: linkTarget, displayPath: linkTarget }, bytes), { code: 'FS_PERMISSION_DENIED' });
  await assert.rejects(fs.writeBytes({ targetKey: secret, displayPath: secret }, bytes), { code: 'FS_PERMISSION_DENIED' });
  assert.equal(await readFile(secret, 'utf8'), 'private data');
});
