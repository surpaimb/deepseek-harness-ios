#!/usr/bin/env node
import { execFile } from 'node:child_process';
import { access, mkdtemp, rename, rm } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const execute = promisify(execFile);
const packageDirectory = dirname(fileURLToPath(import.meta.url));
const sdk = join(packageDirectory, 'SDK');
const [, , command, option, ...extra] = process.argv;

async function prepared(path) {
  try {
    await access(join(path, 'Package.swift'));
    await access(join(path, 'RuntimeManifest.json'));
    return true;
  } catch (error) {
    if (error.code === 'ENOENT') return false;
    throw error;
  }
}

async function prepare() {
  if (await prepared(sdk)) return;
  const temporary = await mkdtemp(join(packageDirectory, '.dsh-ios-'));
  try {
    await execute('/usr/bin/unzip', ['-q', join(packageDirectory, 'runtime.zip'), '-d', temporary]);
    const extracted = join(temporary, 'DSH-iOS');
    if (!await prepared(extracted)) throw new Error('Invalid DSH iOS SDK archive');
    try {
      await rename(extracted, sdk);
    } catch (error) {
      if (!['EEXIST', 'ENOTEMPTY'].includes(error.code) || !await prepared(sdk)) throw error;
    }
  } finally {
    await rm(temporary, { recursive: true, force: true });
  }
}

try {
  if (command !== 'prepare' || (option && option !== '--postinstall') || extra.length) {
    throw new Error('Usage: dsh-ios-runtime prepare');
  }
  if (process.platform === 'darwin') {
    await prepare();
    if (!option) process.stdout.write(`${sdk}\n`);
  } else if (!option) {
    throw new Error('Prepare the native DSH SDK on a Mac with Xcode.');
  }
} catch (error) {
  process.stderr.write(`${error.message}\n`);
  process.exitCode = 1;
}
