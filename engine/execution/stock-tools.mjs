import TerminalSessions, { TerminalError } from '@deepseek-ai/dsh-terminal';
import * as BashTool from '@deepseek-ai/dsh-tool-bash-persistent';
import * as FileTools from '@deepseek-ai/dsh-tool-fs';
import { NativeToolRegistry } from '@deepseek-ai/dsh-tool-registry-native';
import { Bash, defineCommand, latin1FromBytes, MountableFs, ReadWriteFs } from 'just-bash';
import { posix, relative, resolve, sep } from 'node:path';
import { mobileImageLimits, withWorkspaceImageReadSignal } from '../mobile-attachments.mjs';
import { contains } from '../workspace.mjs';
import { checkWorkspaceEntry, shellWorkspace } from './workspace-fs.mjs';
import { runBundledNode } from './bundled-node.mjs';
import { runWorkspaceGit } from './workspace-git.mjs';

const backendType = 'ios-workspace-shell';
const maximumInputBytes = 128 * 1024;
const maximumOutputBytes = 128 * 1024;
const maximumCommandMilliseconds = 30_000;

const textCommands = [
  'awk', 'base64', 'basename', 'bash', 'cat', 'comm', 'cp', 'cut', 'date', 'diff', 'dirname', 'du', 'echo', 'env',
  'expand', 'false', 'file', 'find', 'fold', 'grep', 'head', 'join', 'jq', 'ls', 'mkdir', 'mktemp', 'mv', 'nl',
  'od', 'paste', 'printenv', 'printf', 'pwd', 'rev', 'rg', 'rm', 'rmdir', 'sed', 'seq', 'sh', 'sleep', 'sort',
  'stat', 'strings', 'tac', 'tail', 'tee', 'touch', 'tr', 'tree', 'true', 'unexpand', 'uniq', 'wc', 'xargs',
];

export const workspaceShellCommands = Object.freeze([...textCommands, 'git', 'node'].sort());
export const workspaceToolNames = new Set(['bash', 'read', 'read_image', 'write', 'edit', 'apply_patch']);

class MobileNativeToolRegistry extends NativeToolRegistry {
  #descriptions = new WeakMap();

  #describe(tool) {
    if (tool?.name !== 'read_image') return tool;
    let described = this.#descriptions.get(tool);
    if (!described) {
      const { maxImageBytes, maxImageDimension } = mobileImageLimits;
      described = {
        ...tool,
        description: 'Read a workspace PNG or JPEG and return the image. The current model must accept image input. ' +
          `The source must be at most ${maxImageBytes / (1024 * 1024)} MiB and ${maxImageDimension} pixels per edge. ` +
          'PNG must be non-interlaced and non-animated.',
        execute(args, exec) {
          return withWorkspaceImageReadSignal(exec.signal, () => tool.execute(args, exec));
        },
      };
      this.#descriptions.set(tool, described);
    }
    return described;
  }

  // The tool step uses object identity to match the declaration with its executor.
  get(name, scope) { return this.#describe(super.get(name, scope)); }
  getAll(scope) { return super.getAll(scope).map(tool => this.#describe(tool)); }
}

export const mobileNativeTools = {
  inject: ['tools'],
  apply(ctx) { ctx.tools.setRoot(new MobileNativeToolRegistry()); },
};

export async function installWorkspaceTools(context, getWorkspace) {
  await context.plugin(TerminalSessions);
  context.terminals.registerBackend({
    type: backendType,
    async spawn({ cwd, signal }) {
      signal?.throwIfAborted();
      const workspace = getWorkspace();
      if (!workspace || !cwd || !contains(workspace, cwd)) {
        throw new Error('The terminal working directory must be inside the workspace.');
      }
      return new WorkspaceShell(workspace, cwd);
    },
  });
  await context.plugin(BashTool, {
    backendType,
    timeoutMs: maximumCommandMilliseconds,
    description: 'Run commands in a persistent workspace bash shell. Use relative paths or /workspace. ' +
      'The current directory and exported variables persist for this agent. Conventional file and text commands are supported. ' +
      'Use node --list to see the bundled Node programs. This shell has no network access.',
  });
  await context.plugin(FileTools, { applyPatch: true });
}

function tail(text) {
  const buffer = Buffer.from(text);
  if (buffer.length <= maximumOutputBytes) return { text, truncated: false };
  let offset = buffer.length - maximumOutputBytes;
  while ((buffer[offset] & 0xc0) === 0x80) offset++;
  return { text: buffer.toString('utf8', offset), truncated: true };
}

function terminalText(stdout, stderr) {
  if (!stderr) return stdout;
  // just-bash reports streams separately. Show diagnostics before the stock
  // tool's trailing completion marker, because the tool removes that marker
  // and consumes only the text before it.
  const marker = /__DSH_PERSISTENT_BASH_END_[\da-f-]+:\d+\r?\n$/iu.exec(stdout);
  if (!marker) return stdout + stderr;
  const contents = stdout.slice(0, marker.index);
  return `${contents}${contents && !contents.endsWith('\n') ? '\n' : ''}${stderr}${marker[0]}`;
}

class ShellFiles extends ReadWriteFs {
  #root;

  constructor(root) {
    super({ root, allowSymlinks: false, maxFileReadSize: 8 * 1024 * 1024, maxCopySize: 64 * 1024 * 1024 });
    this.#root = root;
  }

  #check(path) {
    const normalized = posix.resolve('/', path);
    if (normalized.includes(':') || normalized.includes('\\') || normalized.includes('\0')) {
      throw new Error('The shell path contains unsupported characters.');
    }
    return checkWorkspaceEntry(this.#root, resolve(this.#root, `.${normalized}`));
  }

  async readFile(path, options) {
    await this.#check(path);
    return super.readFile(path, options);
  }

  async readFileBytes(path) {
    await this.#check(path);
    return super.readFileBytes(path);
  }

  async readFileBuffer(path) {
    await this.#check(path);
    return super.readFileBuffer(path);
  }

  async appendFile(path, contents, options) {
    await this.#check(path);
    return super.appendFile(path, contents, options);
  }

  async cp(source, destination, options) {
    const pending = [source];
    while (pending.length > 0) {
      const path = pending.pop();
      await this.#check(path);
      if ((await super.stat(path)).isDirectory) {
        for (const name of await super.readdir(path)) pending.push(posix.join(path, name));
      }
    }
    return super.cp(source, destination, options);
  }

  async link() {
    throw new Error('Hard links are unavailable in the workspace shell.');
  }

  async utimes(path, atime, mtime) {
    await this.#check(path);
    return super.utimes(path, atime, mtime);
  }
}

class WorkspaceShell {
  motd = '';
  #shell;
  #cwd;
  #env = {};
  #pending = '';
  #scrollback = '';
  #truncated = false;
  #active;
  #closed = false;

  constructor(workspace, cwd) {
    const directory = relative(workspace, cwd).split(sep).join('/');
    this.#cwd = `${shellWorkspace}${directory ? `/${directory}` : ''}`;
    const filesystem = new ShellFiles(workspace);
    const mounts = [{ mountPoint: shellWorkspace, filesystem }];
    if (sep === '/' && workspace !== shellWorkspace && !contains(workspace, shellWorkspace) && !contains(shellWorkspace, workspace)) {
      mounts.push({ mountPoint: workspace, filesystem });
    }
    this.#shell = new Bash({
      fs: new MountableFs({ mounts }), cwd: this.#cwd, env: { HOME: shellWorkspace },
      commands: textCommands, defenseInDepth: false, executionLimitProfile: 'hardened',
      customCommands: [
        defineCommand('git', (args, ctx) => runWorkspaceGit(workspace, ctx.cwd, args, ctx.signal)),
        defineCommand('node', async (args, ctx) => {
          let stdin;
          try {
            stdin = new TextDecoder('utf-8', { fatal: true }).decode(Buffer.from(latin1FromBytes(ctx.stdin), 'latin1'));
          } catch {
            return { stdout: '', stderr: 'Node program stdin must contain UTF-8 text.\n', exitCode: 2 };
          }
          return runBundledNode(args, { stdin, signal: ctx.signal });
        }),
      ],
      executionLimits: {
        maxExecutionTimeMs: maximumCommandMilliseconds, maxOutputSize: maximumOutputBytes,
        maxInputBytes: maximumInputBytes, maxWorkUnits: 1_000_000, maxLiveBytes: 16 * 1024 * 1024,
        maxFileSystemBytes: 32 * 1024 * 1024,
      },
    });
  }

  startSend({ text, submit, signal }) {
    signal?.throwIfAborted();
    if (this.#closed) throw new TerminalError('The workspace shell is closed.', 'SESSION_CLOSING');
    if (this.#active) throw new TerminalError('The workspace shell is busy.', 'SEND_ACTIVE');
    const input = this.#pending + text;
    if (Buffer.byteLength(input) > maximumInputBytes) throw new Error('The shell input exceeds 128 KiB.');
    this.#pending = submit ? '' : input;
    const controller = new AbortController();
    const runSignal = signal ? AbortSignal.any([signal, controller.signal]) : controller.signal;
    let output = '';
    let truncated = false;
    let settled = false;
    const done = this.#evaluate(submit ? input : '', runSignal).then(result => {
      const retained = tail(result);
      output = retained.text;
      truncated = retained.truncated;
      const scrollback = tail(this.#scrollback + output);
      this.#scrollback = scrollback.text;
      this.#truncated ||= truncated || scrollback.truncated;
      return { viewport: output, waitReason: this.#closed ? 'session_exit' : 'stdin_read',
        sessionStatus: this.status(), truncated };
    }).finally(() => {
      settled = true;
      this.#active = undefined;
    });
    this.#active = { controller, done };
    return {
      done,
      readOutput: () => {
        const last = { delta: output, truncated };
        output = '';
        truncated = false;
        return last;
      },
      cancel() {
        if (settled || controller.signal.aborted) return false;
        controller.abort();
        return true;
      },
    };
  }

  async #evaluate(input, signal) {
    // The stock tool initializes a real PTY by disabling input echo/history.
    // The in-process shell starts with neither, so accept that setup command.
    if (!input || input === 'stty -echo; set +H') return '';
    try {
      const result = await this.#shell.exec(input, {
        cwd: this.#cwd, env: this.#env, signal, rawScript: true,
      });
      if (!signal.aborted) {
        const pwd = result.env.PWD;
        if (pwd?.startsWith('/') && (await this.#shell.fs.stat(pwd).catch(() => null))?.isDirectory) {
          this.#cwd = pwd;
        }
        this.#env = Object.fromEntries(Object.entries(result.env).filter(([name]) => /^[a-zA-Z_][a-zA-Z0-9_]*$/.test(name)));
      }
      return terminalText(result.stdout, result.stderr);
    } catch (error) {
      if (signal.aborted) return '';
      throw error;
    }
  }

  read({ offset = 0, count = 500 }) {
    if (!Number.isSafeInteger(offset) || offset < 0 || !Number.isSafeInteger(count) || count <= 0) {
      throw new RangeError('Invalid workspace shell scrollback page.');
    }
    const lines = this.#scrollback ? this.#scrollback.split('\n') : [];
    const totalLines = lines.length;
    const end = Math.max(0, totalLines - offset);
    const selected = lines.slice(Math.max(0, end - count), end);
    return { text: selected.join('\n'), totalLines, lineBegin: offset, lineEnd: offset + selected.length,
      truncated: this.#truncated };
  }

  status() {
    return this.#closed ? { kind: 'exited', exitCode: null, signal: null } : { kind: 'running' };
  }

  async signal() {
    throw new Error('The workspace shell has no OS process group. Cancel the active send operation instead.');
  }

  async close() {
    this.#closed = true;
    if (this.#active) {
      this.#active.controller.abort();
      await this.#active.done.catch(() => {});
    }
  }
}
