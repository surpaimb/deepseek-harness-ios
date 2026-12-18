import { randomUUID } from 'node:crypto';
import { stripTypeScriptTypes } from 'node:module';
import { PtcImage, PtcInspectableValue, PtcRuntime, PtcRuntimeError } from '@deepseek-ai/dsh-ptc-runtime';
import { snapshotJsonValue } from '@deepseek-ai/dsh-util-values';
import { workspaceDiscoveryToolNames } from './execution/workspace-discovery.mjs';
import { compileMobileScopedRepl } from './mobile-scoped-repl.mjs';

export const mobileProgramTool = 'read_workspace_text';
export const mobileProgramTools = Object.freeze([mobileProgramTool, ...workspaceDiscoveryToolNames]);

const maxSourceBytes = 32 * 1024;
const maxTransferBytes = 32 * 1024;
const maxOutputBytes = 32 * 1024;
const maxDiagnosticBytes = 2048;
const timeLimit = Object.freeze({ defaultMs: 12_000, maxMs: 30_000 });
const maxConcurrentRuns = 2;
const maxRetainedEnvironments = 2;
const maxCallsPerRun = 16;
const errorKinds = new Set(['exception', 'timeout', 'abort', 'worker-exit', 'invalid-output', 'output-limit', 'protocol']);
const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;

function failure(kind, message) {
  return { output: [], error: { kind, message } };
}

function invalid(message) {
  return new PtcRuntimeError(message, 'PTC_RUNTIME_INVALID_ARGUMENT');
}

function withinBytes(value, limit) {
  return typeof value === 'string' && Buffer.byteLength(value) <= limit;
}

function isIdentity(value) {
  return typeof value === 'string' && uuid.test(value);
}

async function closeBridge(runtime) {
  runtime.bridgeId = undefined;
  runtime.supportsRetainedPrograms = false;
  runtime.supportsScopedPrograms = false;
  const active = [...runtime.activeRuns.values()];
  for (const run of active) run.controller.abort();
  for (const environment of runtime.retainedEnvironments.values()) runtime.retireEnvironment(environment);
  await Promise.all(active.map(run => run.finished.promise));
}

function wireJson(value) {
  const detached = snapshotJsonValue(value);
  if (detached === undefined || !withinBytes(JSON.stringify(detached), maxTransferBytes)) {
    throw invalid('The mobile program binding requires bounded lossless JSON');
  }
  return detached;
}

function normalizeHostResult(result) {
  if (!result || typeof result !== 'object' || !Array.isArray(result.output) || result.output.length > 1024) {
    return failure('protocol', 'The QuickJS runner returned an invalid result');
  }
  let outputBytes = 0;
  for (const fragment of result.output) {
    if (fragment?.type !== 'text' || typeof fragment.text !== 'string') {
      return failure('protocol', 'The QuickJS runner returned an unsupported output fragment');
    }
    outputBytes += Buffer.byteLength(fragment.text);
    if (outputBytes > maxOutputBytes) return failure('output-limit', 'The QuickJS result exceeded the output budget');
  }
  const normalized = { output: result.output.map(({ text }) => ({ type: 'text', text })) };
  if (result.outputTruncated === true) normalized.outputTruncated = true;
  if (result.error !== undefined) {
    const { kind, message } = result.error ?? {};
    if (!errorKinds.has(kind) || !withinBytes(message, maxDiagnosticBytes)) {
      return failure('protocol', 'The QuickJS runner returned an invalid failure');
    }
    normalized.error = { kind, message };
  } else if (Object.hasOwn(result, 'value')) {
    try { normalized.value = wireJson(result.value); }
    catch { return failure('invalid-output', 'The QuickJS runner returned an invalid completion'); }
  }
  return normalized;
}

// Use a separate provider identity for the preset-scoped registry so that
// existing mobile-ptc and ACP consumers retain their stateless contract.
class RetainedMobileProgramRuntime {
  language = 'typescript';
  isolation = 'quickjs-context';
  retainsState = true;

  constructor(bridge, programFormat) {
    this.bridge = bridge;
    this.programFormat = programFormat;
  }
  get scoped() { return this.programFormat === 'scoped-repl'; }
  get enabled() {
    return this.scoped ? this.bridge.supportsScopedPrograms : this.bridge.supportsRetainedPrograms;
  }
  get timeout() { return this.bridge.timeout; }
  get executionInstructions() {
    if (this.scoped) {
      return 'Use a TypeScript cell with erasable types and top-level await. Successful cells copy their top-level declarations into the next cell in this conversation. A later cell can declare the same name again. Use inspect(...values) to report results. Always use the current tools bindings and request approval for each call. Failed or cancelled cells, workspace changes, host resets, and runner stops clear the environment. No system, network, module, image, or direct file APIs are available.';
    }
    return 'Use an async function body with erasable TypeScript and inspect(...values) for bounded output. Successful programs in this conversation can share values explicitly assigned to globalThis. Local declarations end with each run. Use current tools bindings each run; tool calls need approval. The environment may be cleared after a failed or cancelled run, a workspace change, host reset, or runner stop. No system, network, module, image, or direct file APIs are available.';
  }

  resolve(request) { return this.bridge.resolve(request); }
  async run(spec) {
    const owner = spec.stateOwner;
    if (!owner?.session || this.bridge.ctx.agents.get(owner.session.id) !== owner) {
      throw invalid('A live Agent must own the retained mobile program environment');
    }
    return this.bridge.runProgram(spec, owner, this);
  }
  release(owner) { return this.bridge.releaseOwner(owner); }
  reportStateLoss(owner) { owner.ctx.emit('ptc-runtime/state-lost', { runtime: this, owner }); }
}

export class MobileProgramRuntime extends PtcRuntime {
  static inject = ['agents'];

  language = 'typescript';
  isolation = 'quickjs-context';
  activeRuns = new Map();
  retainedEnvironments = new Map();
  retained = new RetainedMobileProgramRuntime(this, 'function-body');
  scoped = new RetainedMobileProgramRuntime(this, 'scoped-repl');
  bridgeId;
  supportsRetainedPrograms = false;
  supportsScopedPrograms = false;
  disposed = false;

  constructor(ctx, { transport }) {
    super(ctx);
    this.transport = transport;
    ctx.on('dispose', () => {
      this.disposed = true;
      return closeBridge(this);
    });
    ctx.on('session/event', (session, event) => {
      const directoryChanged = event.type === 'workspace-root/change' || event.type === 'working-directory/change';
      const ownerInvalidated = event.type === 'agent-preset/selected' ||
        (event.type === 'turn/end' && event.data?.reason?.kind === 'aborted');
      if (!directoryChanged && !ownerInvalidated) return;
      for (const environment of this.retainedEnvironments.values()) {
        if (environment.owner.session !== session) continue;
        if (ownerInvalidated || environment.cwd !== event.data.cwd || event.data.host) this.retireEnvironment(environment);
      }
    }, { global: true });
  }

  get enabled() { return this.bridgeId !== undefined; }
  get timeout() { return timeLimit; }
  get executionInstructions() {
    return 'Each run starts in a fresh isolated QuickJS context. Use erasable TypeScript syntax, await the declared workspace bindings, and use inspect(...values) for bounded text and JSON output. No system, network, module, image, or direct file APIs are available.';
  }

  enable(bridgeId, { supportsRetainedPrograms = false, supportsScopedPrograms = false } = {}) {
    if (this.disposed) throw new PtcRuntimeError('The mobile program runtime has closed', 'PTC_RUNTIME_UNAVAILABLE');
    if (!isIdentity(bridgeId)) throw invalid('The mobile program bridge identifier is invalid');
    if (this.enabled && this.bridgeId !== bridgeId) {
      throw new PtcRuntimeError('The mobile program bridge is already connected', 'PTC_RUNTIME_CONFLICT');
    }
    if (supportsScopedPrograms && !supportsRetainedPrograms) {
      throw invalid('The scoped program bridge requires retained program support');
    }
    if (this.enabled && (this.supportsRetainedPrograms !== supportsRetainedPrograms ||
        this.supportsScopedPrograms !== supportsScopedPrograms)) {
      throw new PtcRuntimeError('Reconnect the mobile program bridge to change capabilities', 'PTC_RUNTIME_CONFLICT');
    }
    this.bridgeId = bridgeId;
    this.supportsRetainedPrograms = supportsRetainedPrograms;
    this.supportsScopedPrograms = supportsScopedPrograms;
  }

  disable(bridgeId) {
    this.requireBridge(bridgeId);
    return closeBridge(this);
  }

  requireBridge(bridgeId) {
    if (!isIdentity(bridgeId) || bridgeId !== this.bridgeId) throw invalid('The mobile program bridge is not connected');
  }

  retireEnvironment(environment) {
    const { owner, bridgeId, ownerId, run, ready } = environment;
    if (this.retainedEnvironments.get(owner) !== environment) return;
    // Revoke admission before signaling cancellation or asking the host to free the old context.
    this.retainedEnvironments.delete(owner);
    run?.controller.abort();
    this.transport.notify('ptc/release', { bridgeId, ownerId });
    if (ready) environment.provider.reportStateLoss(owner);
  }

  async releaseOwner(owner) {
    const environment = this.retainedEnvironments.get(owner);
    if (!environment) return;
    this.retireEnvironment(environment);
    await environment.run?.finished.promise;
  }

  claimEnvironment(owner, cwd, bridgeId, provider) {
    let environment = this.retainedEnvironments.get(owner);
    if (!environment) {
      if (this.retainedEnvironments.size >= maxRetainedEnvironments) {
        const oldestIdle = [...this.retainedEnvironments.values()].find(candidate => !candidate.run);
        if (!oldestIdle) throw new PtcRuntimeError('The mobile program runtime is busy', 'PTC_RUNTIME_CONFLICT');
        this.retireEnvironment(oldestIdle);
      }
      environment = { owner, bridgeId, ownerId: randomUUID(), cwd, provider, ready: false };
    }
    // Keep idle environments in last-admitted order for bounded eviction.
    this.retainedEnvironments.delete(owner);
    this.retainedEnvironments.set(owner, environment);
    return environment;
  }

  resolve(request) {
    if (request.sandboxPolicy !== undefined || request.timeoutMs === null) {
      throw invalid('The mobile program runtime cannot expand its authority or disable its deadline');
    }
    if (request.cwd !== undefined && (typeof request.cwd !== 'string' || !request.cwd.startsWith('/'))) {
      throw invalid('The mobile program runtime requires an absolute working directory');
    }
    const budget = request.timeoutMs ?? timeLimit.defaultMs;
    if (!Number.isFinite(budget) || budget < 1) throw invalid('The mobile program deadline must be at least one millisecond');
    return { ...request, cwd: request.cwd ?? '/', timeoutMs: Math.min(timeLimit.maxMs, Math.ceil(budget)) };
  }

  run(spec) { return this.runProgram(spec); }

  async runProgram(spec, owner, provider) {
    const bridgeId = this.bridgeId;
    if (bridgeId === undefined || this.disposed || (provider !== undefined && !provider.enabled)) {
      return failure('abort', 'The mobile program runtime is disabled');
    }
    let environment = this.retainedEnvironments.get(owner);
    if (this.activeRuns.size >= maxConcurrentRuns || environment?.run) {
      throw new PtcRuntimeError('The mobile program runtime is busy', 'PTC_RUNTIME_CONFLICT');
    }
    if (environment && (environment.cwd !== spec.cwd || environment.provider !== provider)) {
      this.retireEnvironment(environment);
      environment = undefined;
    }
    const loseState = result => {
      if (environment) this.retireEnvironment(environment);
      return result;
    };
    if (spec.signal?.aborted) return loseState(failure('abort', 'The mobile program was cancelled'));
    if (!withinBytes(spec.program, maxSourceBytes) || !Number.isSafeInteger(spec.timeoutMs) ||
        spec.timeoutMs < 1 || spec.timeoutMs > timeLimit.maxMs || spec.sandboxPolicy !== undefined) {
      throw invalid('Invalid mobile program source or deadline');
    }
    const deadline = performance.now() + spec.timeoutMs;
    // Parse/type-strip with the pinned Node runtime. Only QuickJS executes the resulting source.
    let source;
    let scoped;
    try {
      if (provider?.scoped) {
        scoped = compileMobileScopedRepl(spec.program, environment?.bindings, {
          discardCompletion: spec.discardCompletion === true,
        });
        source = scoped.source;
      } else {
        const opening = 'async function __dshProgram() {\n';
        const closing = '\n}';
        const parsed = stripTypeScriptTypes(opening + spec.program + closing, { mode: 'strip' });
        source = parsed.slice(opening.length, -closing.length);
      }
    } catch {
      const message = provider?.scoped
        ? 'Use a scoped TypeScript cell with erasable types and supported top-level declarations'
        : 'The mobile program must be an async function body with erasable TypeScript syntax';
      return loseState(failure('exception', message));
    }
    const remaining = Math.ceil(deadline - performance.now());
    if (remaining < 1) return loseState(failure('timeout', 'The mobile program deadline expired'));
    if (!withinBytes(source, scoped ? 64 * 1024 : maxSourceBytes)) {
      return loseState(failure('protocol', 'The mobile program exceeds the source budget'));
    }
    const binding = spec.bindings.find(item => item.global === 'tools');
    // Even tool registrations contributed directly by an ACP scope cannot expand this runner's tool set.
    const functions = new Map(mobileProgramTools.filter(name => binding && Object.hasOwn(binding.functions, name))
      .map(name => [name, binding.functions[name]]));
    const bindings = [{ global: 'tools', functions: [...functions.keys()],
      errorClass: { name: 'ToolCallError', memberNameProperty: 'toolName' } }];
    const runId = randomUUID();
    const controller = new AbortController();
    const timeout = AbortSignal.timeout(remaining);
    const signal = AbortSignal.any([controller.signal, timeout, ...(spec.signal ? [spec.signal] : [])]);
    const finished = Promise.withResolvers();
    const run = { bridgeId, controller, signal, functions, finished, calls: new Set() };
    if (owner !== undefined) {
      environment = this.claimEnvironment(owner, spec.cwd, bridgeId, provider);
      environment.run = run;
    }
    this.activeRuns.set(runId, run);
    try {
      const result = await this.transport.request('ptc/execute', {
        bridgeId, runId, source, bindings, timeoutMs: remaining, discardCompletion: spec.discardCompletion === true,
        ...(environment ? { ownerId: environment.ownerId } : {}),
        ...(scoped ? { scoped: { carryIndices: scoped.carryIndices, bindingCount: scoped.bindings.length } } : {}),
      }, signal);
      if (signal.aborted) return loseState(stopped(signal, timeout));
      const normalized = normalizeHostResult(result);
      if (normalized.error) return loseState(normalized);
      if (environment) {
        environment.ready = true;
        if (scoped) environment.bindings = scoped.bindings;
      }
      return normalized;
    } catch {
      return loseState(signal.aborted ? stopped(signal, timeout) : failure('worker-exit', 'The QuickJS runner closed before completing the program'));
    } finally {
      controller.abort();
      if (environment) delete environment.run;
      this.activeRuns.delete(runId);
      finished.resolve();
    }
  }

  async invoke({ bridgeId, runId, callId, namespace, name, args }) {
    const run = this.activeRuns.get(runId);
    if (!run || run.bridgeId !== bridgeId || this.bridgeId !== bridgeId || run.signal.aborted) {
      throw invalid('The mobile program run has ended');
    }
    const callable = run.functions.get(name);
    if (namespace !== 'tools' || !callable ||
        !isIdentity(callId) ||
        run.calls.has(callId) || run.calls.size >= maxCallsPerRun) {
      throw invalid('This mobile program binding request is unavailable or repeated');
    }
    run.calls.add(callId);
    const value = await callable(wireJson(args), run.signal);
    run.signal.throwIfAborted();
    if (value instanceof PtcImage) throw invalid('Image results are unavailable in mobile programs');
    return { value: wireJson(value instanceof PtcInspectableValue ? value.value : value) };
  }
}

function stopped(signal, timeout) {
  return timeout.aborted && signal.reason === timeout.reason ? failure('timeout', 'The mobile program deadline expired')
    : failure('abort', 'The mobile program was cancelled');
}
