import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { workerData } from 'node:worker_threads';
import { blockNetworkAndProcesses } from './offline-worker-guard.mjs';

const { cli, project, store } = workerData;
blockNetworkAndProcesses();

process.env.CI = 'true';
process.env.HOME = project;
process.env.XDG_CONFIG_HOME = join(project, 'config');
process.env.XDG_CACHE_HOME = join(project, 'cache');
process.env.XDG_DATA_HOME = join(project, 'data');
process.env.PNPM_HOME = join(project, 'pnpm-home');
process.cwd = () => project;
process.argv = [
  process.execPath, cli, 'install', '--offline', '--frozen-lockfile', '--prod', '--no-optional',
  '--ignore-scripts', '--store-dir', store, '--reporter=append-only',
  '--config.manage-package-manager-versions=false', '--config.package-import-method=copy',
  // This exact lockfile was verified during host staging and ships with the executable.
  '--config.trust-lockfile=true',
];
await import(pathToFileURL(cli));
