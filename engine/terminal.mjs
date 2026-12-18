import { readWorkspaceText, validateWorkspacePath } from './workspace.mjs';
import { validateSessionId } from './persistence.mjs';
import { runWorkspaceGit } from './execution/workspace-git.mjs';
import { runBundledNode } from './execution/bundled-node.mjs';

const commands = new Set(['cat', 'cut', 'echo', 'grep', 'head', 'ls', 'printf', 'pwd', 'sleep', 'sort', 'tail', 'tr', 'uniq', 'wc']);
export const workspaceTerminalCommands = Object.freeze([...commands, 'git', 'node'].sort());
const virtualWorkspace = '/workspace';
const maxOutputSize = 128 * 1024;
const maxStdinSize = 64 * 1024;
const maxConcurrentRuns = 4;

export class WorkspaceTerminal {
  #runs = new Map();
  #closed = false;

  run(workspace, { runId, command, args = [], stdin = '', workspaceFiles = [], timeoutMs = 2000 }) {
    validateSessionId(runId);
    if (this.#closed) throw new Error('Terminal is closed');
    if (!workspaceTerminalCommands.includes(command)) throw new Error('Command is unavailable in the workspace terminal');
    if (!Array.isArray(args) || args.length > 64 ||
        args.some(value => typeof value !== 'string' || value.length > 4096 || value.includes('\0'))) {
      throw new Error('Provide up to 64 literal arguments');
    }
    if (typeof stdin !== 'string' || Buffer.byteLength(stdin) > maxStdinSize) throw new Error('Terminal stdin is limited to 64 KiB');
    if (!Array.isArray(workspaceFiles) || workspaceFiles.length > 8) throw new Error('Provide up to eight workspace files');
    if (!Number.isSafeInteger(timeoutMs) || timeoutMs < 10 || timeoutMs > 5000) throw new Error('Terminal timeout must be from 10 to 5000 ms');
    if (this.#runs.has(runId)) throw new Error('Terminal run is already active');
    if (this.#runs.size >= maxConcurrentRuns) throw new Error('Terminal is at capacity');
    const paths = [...new Set(workspaceFiles.map(validateWorkspacePath))];
    const controller = new AbortController();
    const deadline = AbortSignal.timeout(timeoutMs);
    const signal = AbortSignal.any([controller.signal, deadline]);
    const operation = this.#execute(workspace, command, args, stdin, paths, signal, timeoutMs)
      .catch(error => {
        if (!signal.aborted) throw error;
        return { stdout: '', stderr: '', exitCode: 124 };
      }).then(result => ({
        ...result,
        // The interpreter's timeout can complete before the external timer fires.
        timedOut: signal.aborted ? signal.reason === deadline.reason : result.exitCode === 124,
        cancelled: signal.aborted && signal.reason === controller.signal.reason,
      }))
      .finally(() => this.#runs.delete(runId));
    this.#runs.set(runId, { controller, operation });
    return operation;
  }

  async #execute(workspace, command, args, stdin, paths, signal, timeoutMs) {
    if (command === 'git') {
      if (stdin || paths.length) throw new Error('Git uses the active workspace and takes no stdin here');
      return runWorkspaceGit(workspace, workspace, args, signal);
    }
    const files = Object.create(null);
    for (const path of paths) {
      files[path] = await readWorkspaceText(workspace, path, signal);
    }
    signal.throwIfAborted();
    if (command === 'node') return runBundledNode(args, { stdin, files, signal });
    const { Bash } = await import('just-bash/browser');
    const shell = new Bash({
      commands: [...commands],
      files: Object.fromEntries(Object.entries(files).map(([path, text]) => [`${virtualWorkspace}/${path}`, text])),
      cwd: virtualWorkspace, env: {},
      defenseInDepth: false, executionLimitProfile: 'hardened',
      executionLimits: {
        maxExecutionTimeMs: timeoutMs, maxOutputSize, maxFileSystemBytes: 1024 * 1024,
        maxInputBytes: 1024 * 1024, maxLiveBytes: 4 * 1024 * 1024, maxWorkUnits: 100_000,
      },
    });
    const { stdout, stderr, exitCode } = await shell.exec(command, { args, stdin, signal });
    return { stdout, stderr, exitCode };
  }

  cancel(runId) {
    validateSessionId(runId);
    const run = this.#runs.get(runId);
    if (!run) return { cancelled: false };
    run.controller.abort();
    return { cancelled: true };
  }

  async close() {
    this.#closed = true;
    const runs = [...this.#runs.values()];
    for (const run of runs) run.controller.abort();
    await Promise.allSettled(runs.map(run => run.operation));
  }
}
