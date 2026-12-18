import { parentPort, workerData } from 'node:worker_threads';
import { bundledNodePrograms } from './node-programs/index.mjs';

try {
  const { name, input } = workerData;
  const { default: run } = await bundledNodePrograms[name]();
  const code = await run(input);
  if (!Number.isInteger(code) || code < 0 || code > 125) throw new Error('Invalid bundled program exit status');
  process.exitCode = code;
} catch {
  process.stderr.write('The bundled Node program could not finish.\n');
  process.exitCode = 1;
} finally {
  parentPort.close();
}
