import childProcess from 'node:child_process';
import http from 'node:http';
import https from 'node:https';
import net from 'node:net';
import tls from 'node:tls';
import dgram from 'node:dgram';
import { syncBuiltinESMExports } from 'node:module';

// Defense in depth for separately reviewed app-bundle code in a dedicated Worker.
export function blockNetworkAndProcesses() {
  const blocked = () => { throw new Error('Network, executable loaders and subprocesses are unavailable in this Worker'); };
  for (const command of ['spawn', 'spawnSync', 'exec', 'execSync', 'execFile', 'execFileSync', 'fork']) {
    childProcess[command] = blocked;
  }
  for (const module of [http, https]) module.request = module.get = blocked;
  net.Socket.prototype.connect = blocked;
  tls.connect = blocked;
  dgram.createSocket = blocked;
  globalThis.fetch = blocked;
  process.dlopen = blocked;
  syncBuiltinESMExports();
}
