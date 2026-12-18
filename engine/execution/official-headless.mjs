import { randomUUID } from 'node:crypto';
import { lstat } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';

const shippedModule = new URL('../OfficialHeadless/lib/index.js', import.meta.url);
const promptLimit = 16 * 1024;
const outputLimit = 256 * 1024;
const sessionPattern = /^headless-[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/;

export function isHeadlessSession(id) {
  return typeof id === 'string' && sessionPattern.test(id);
}

export function openOfficialHeadless(root, openSession, module = shippedModule) {
  let active;

  async function available() {
    try { return (await lstat(fileURLToPath(module))).isFile(); }
    catch (error) {
      if (error.code === 'ENOENT') return false;
      throw error;
    }
  }

  async function capture(run, { sessionId, task, format }) {
    if (!await available()) throw new Error('The official DSH one-shot runner is not shipped');
    const { runWithHostIO } = await import(module);
    run.signal.throwIfAborted();
    const agent = await openSession(sessionId, true);
    run.signal.throwIfAborted();
    if (!agent || agent.status !== 'idle') throw new Error('The one-shot session is not idle');

    const stop = () => agent.cancel({ kind: 'user' });
    run.signal.addEventListener('abort', stop, { once: true });
    let bytes = 0;
    const streams = { stdout: [], stderr: [] };
    const captureOutput = target => ({ write(chunk) {
      bytes += Buffer.byteLength(chunk);
      if (bytes <= outputLimit) streams[target].push(chunk);
    } });
    let exitCode;
    try {
      await runWithHostIO(root, { sessionId, task, json: format === 'json' }, {
        agent, signal: run.signal, stdout: captureOutput('stdout'), stderr: captureOutput('stderr'),
        exit(code) { exitCode = code; },
      });
      if (bytes > outputLimit) throw new Error('The one-shot output exceeded 256 KiB. The session is available in history.');
      if (exitCode !== 0 && exitCode !== 1) throw new Error('The one-shot runner ended without a terminal result');
      return { sessionId, format, exitCode, stdout: streams.stdout.join(''), stderr: streams.stderr.join('') };
    } finally {
      run.signal.removeEventListener('abort', stop);
    }
  }

  return {
    async dispatch(action, params) {
      if (action === 'info' && Object.keys(params).length === 0) return { available: await available() };
      if (action === 'prepare' && Object.keys(params).length === 0) {
        if (!await available()) throw new Error('The official DSH one-shot runner is not shipped');
        const sessionId = `headless-${randomUUID()}`;
        await openSession(sessionId, false);
        return { sessionId };
      }
      const { sessionId, task, format } = params;
      if (action !== 'run' || Object.keys(params).length !== 3 || !isHeadlessSession(sessionId) ||
          typeof task !== 'string' || !task.trim() || task.trim() === '-' || Buffer.byteLength(task) > promptLimit ||
          (format !== 'text' && format !== 'json')) {
        throw new Error('Choose a one-shot session, a task up to 16 KiB and text or JSON output');
      }
      if (active) throw new Error('An official DSH one-shot task is already running');
      const controller = new AbortController();
      const signal = AbortSignal.any([controller.signal, AbortSignal.timeout(90_000)]);
      const job = { sessionId, controller, signal };
      active = job;
      job.result = capture(job, { sessionId, task, format });
      try { return await job.result; }
      finally { active = undefined; }
    },
    cancel(sessionId) {
      if (active?.sessionId !== sessionId) return false;
      active.controller.abort(new Error('The one-shot task was cancelled'));
      return true;
    },
    async close() {
      const job = active;
      job?.controller.abort(new Error('Runtime is closing'));
      await job?.result.catch(() => {});
    },
  };
}
