import { isAbsolute, join, resolve } from 'node:path';
import { mkdir } from 'node:fs/promises';
import { Context } from '@deepseek-ai/cordis';
import Timer from '@deepseek-ai/cordis-plugin-timer';
import AgentRegistry from '@deepseek-ai/dsh-agent';
import AgentLoop from '@deepseek-ai/dsh-agent-loop';
import Commands from '@deepseek-ai/dsh-commands';
import DeepSeekAuth from '@deepseek-ai/dsh-deepseek-auth';
import LlmRuntime from '@deepseek-ai/dsh-llm';
import PlanMode from '@deepseek-ai/dsh-plan-mode';
import { HarnessSdkJsonRpcServer } from '@deepseek-ai/dsh-sdk-jsonrpc-server';
import PersistedSessionData from '@deepseek-ai/dsh-session-data-persisted';
import Sessions, { validateSessionLog } from '@deepseek-ai/dsh-session-store';
import { assertContiguous, assertVersion, materializeCreateHeader, validateStoredEvents } from '@deepseek-ai/dsh-session-persistence';
import SessionProjections from '@deepseek-ai/dsh-session-projection';
import SessionQuery from '@deepseek-ai/dsh-session-query';
import Skills from '@deepseek-ai/dsh-skill';
import Subagents from '@deepseek-ai/dsh-subagent';
import * as SpawnSubagent from '@deepseek-ai/dsh-subagent-spawn-in-process';
import SystemPrompt from '@deepseek-ai/dsh-system-prompt';
import * as AskUser from '@deepseek-ai/dsh-tool-ask-user';
import * as ToolSkill from '@deepseek-ai/dsh-tool-skill';
import * as ToolSubagent from '@deepseek-ai/dsh-tool-subagent';
import * as ToolTodo from '@deepseek-ai/dsh-tool-todo';
import Tools from '@deepseek-ai/dsh-tools';
import UserApproval from '@deepseek-ai/dsh-user-approval';
import UserQuestions from '@deepseek-ai/dsh-user-questions';
import WorkingDirectory from '@deepseek-ai/dsh-working-directory';
import * as WorkingDirectoryContext from '@deepseek-ai/dsh-working-directory-context';
import { acpMcpOnDemandAvailable, createAcpBridge } from './acp.mjs';
import { AcpMcpRelay, compileAcpMcpPolicy } from './acp-mcp.mjs';
import { authorizeBundledMcpPrograms, BundledMcpLease, readBundledMcpPrograms } from './execution/bundled-mcp.mjs';
import { bundledToolNames, openBundledPlugins } from './bundled-plugins.mjs';
import { importDeepSeekHistory, previewDeepSeekHistoryBranches } from './deepseek-history.mjs';
import { dispatchDSBotRouting } from './ds-bot-routing.mjs';
import { featureSupport } from './feature-support.mjs';
import { bundledNodeProgramNames } from './execution/bundled-node.mjs';
import { openOfflinePackages } from './execution/offline-pnpm.mjs';
import { openOfficialCLI } from './execution/official-cli.mjs';
import { isHeadlessSession, openOfficialHeadless } from './execution/official-headless.mjs';
import { workspaceFileSystem } from './execution/workspace-fs.mjs';
import { prepareWorkspaceDiscovery, workspaceDiscoveryToolNames } from './execution/workspace-discovery.mjs';
import { installWorkspaceTools, mobileNativeTools, workspaceShellCommands, workspaceToolNames } from './execution/stock-tools.mjs';
import { registerHostTool, validateHostTools } from './host-tools.mjs';
import { handleLiveInput, liveInputMethods } from './live-input.mjs';
import { previewMcpConfiguration } from './mcp-configuration.mjs';
import { appendArchiveImages, MobileAttachmentStore, restoreArchiveImages } from './mobile-attachments.mjs';
import { handleMobilePreset, isMobilePreset, mobilePresetMethods, mountMobilePresets, resetMobileProgram } from './mobile-presets.mjs';
import { MobileProgramRuntime } from './mobile-program-runtime.mjs';
import { MobileSessionPersistence, portableSessionFormat, validateSessionId } from './persistence.mjs';
import { mountProvider } from './providers.mjs';
import { mountMobileSchedule, validateScheduleTarget } from './schedule.mjs';
import { sandboxWorkspaceRebase } from './sandbox-workspace.mjs';
import { observeSessionReading } from './session-reading.mjs';
import { sessionRecovery } from './session-recovery.mjs';
import { createSideSession, renameSideSession } from './side-sessions.mjs';
import { openSkillPackages, skillResourceToolName } from './skill-packages.mjs';
import { installSubagentRoster } from './subagent-roster.mjs';
import { WorkspaceTerminal, workspaceTerminalCommands } from './terminal.mjs';
import { canonicalDirectory, contains, readWorkspaceText, validateWorkspacePath } from './workspace.mjs';

const workspaceTool = 'read_workspace_text';
const credentialRef = 'DSH_HOST_MODEL_API_KEY';
const allowedMethods = new Set([
  'session/prompt', 'session/query', 'session/resume', 'session/wait',
  'session/working-directory/get', 'session/working-directory/set',
]);

export async function createRuntime(dataPath, transport) {
  if (typeof dataPath !== 'string' || !isAbsolute(dataPath)) throw new Error('Use an absolute runtime data directory');
  await mkdir(dataPath, { recursive: true, mode: 0o700 });
  const dataDirectory = await canonicalDirectory(dataPath);
  const root = new Context();
  const terminal = new WorkspaceTerminal();
  const offlinePackages = openOfflinePackages(dataDirectory);
  const officialCLI = openOfficialCLI(dataDirectory);
  let sdk;
  const officialHeadless = openOfficialHeadless(root, async (sessionId, resume) => {
    if (!root.agents.get(sessionId)) {
      await sdk.handleRequest(resume ? 'session/resume' : 'session/working-directory/get', { sessionId });
    }
    return root.agents.get(sessionId);
  });
  let credential;
  let workspace;
  let rebaseWorkspace = snapshot => snapshot;
  let initialized = false;
  let approvalsEnabled = false;
  let initializing = false;
  let closing;
  let modelRoute;
  let acpConnection;
  let updatingMcp = false;
  let bundledPlugins;
  let skillPackages;
  let schedule;
  let reading;
  let recovery;
  let timelineEnabled = false;
  let scheduleWrites = Promise.resolve();
  let validateMcpServers = compileAcpMcpPolicy();
  const bundledMcpPrograms = await readBundledMcpPrograms();
  let approvedMcpEndpoints = [];
  let approvedMcpPrograms = new Map();
  const hostToolNames = new Set();
  const managedApprovals = new WeakMap();
  const discoveryApprovals = new WeakMap();
  let managedHostTools = { revision: null, definitions: [], disposers: [], names: new Set() };

  root.provide('launchEnvironment', {
    get: name => name === credentialRef && credential !== undefined
      ? { value: credential, source: 'process' } : undefined,
  });

  try {
    await root.plugin(LlmRuntime);
    await root.plugin(DeepSeekAuth);
    await root.plugin(Timer);
    await root.plugin(MobileSessionPersistence, {
      root: join(dataDirectory, 'sessions'), workspace: () => workspace,
      rebaseWorkspace: (snapshot, forWrite) => rebaseWorkspace(snapshot, forWrite),
      removeImages: ids => root.attachments.removeUnreferencedImages(ids),
    });
    await root.plugin(PersistedSessionData);
    await root.plugin(Sessions);
    await root.plugin(SessionProjections);
    await root.plugin(SystemPrompt, {
      personaPrefix: 'You are the assistant in a mobile workspace. Use the available tools when needed and explain actionable results.',
    });
    await root.plugin(workspaceFileSystem(() => workspace));
    await root.plugin(WorkingDirectory);
    await root.plugin(WorkingDirectoryContext);
    await root.plugin(Tools);
    await root.plugin(mobileNativeTools);
    await root.plugin(UserApproval);
    await root.plugin(MobileAttachmentStore, { directory: join(dataDirectory, 'attachments', 'images') });
    await installWorkspaceTools(root, () => workspace);
    await root.plugin(AgentRegistry);
    await root.plugin(MobileProgramRuntime, { transport });
    await root.plugin(AgentLoop);
    await root.plugin(Commands);
    await root.plugin(UserQuestions);
    await root.plugin(AskUser);
    await root.plugin(ToolTodo, { allowParallelInProgress: false });
    await root.plugin(PlanMode, {
      section: 'You are in plan mode. Explore and design first. Present a complete markdown plan using exit_plan_mode so the user can review it before implementation.',
    });
    await root.plugin(SessionQuery);
    await root.plugin(Subagents, { maxActiveSubagents: 2 });
    await root.plugin(SpawnSubagent);
    await root.plugin(ToolSubagent, { provider: 'spawn', maxDepth: 1 });
    installSubagentRoster(root);
    await root.plugin(Skills);
    await root.plugin(ToolSkill);
    bundledPlugins = await openBundledPlugins(root, dataDirectory, {
      listTrash: () => root.sessionPersistence.listTrash(),
    });
    skillPackages = await openSkillPackages(root, dataDirectory, () => workspace);

    root.on('agent/assistant-stream', ({ agent, frame }) => {
      transport.notify('session.assistant-stream', { sessionId: agent.session.id, frame });
    });
    root.on('tools/pre-execute', async (call, next) => {
      if (call.name === 'subagent' && typeof call.arguments?.cwd === 'string') {
        const directory = await canonicalDirectory(resolve(await root.workingDirectory.ensure(call.agent), call.arguments.cwd));
        if (!contains(workspace, directory)) return { kind: 'deny', reason: 'Child directory is outside the workspace' };
      }
      const isWorkspaceTool = call.name === workspaceTool;
      const isWorkspaceDiscovery = call.parent !== undefined && workspaceDiscoveryToolNames.includes(call.name);
      const isManagedTool = managedHostTools.names.has(call.name);
      if (!isWorkspaceTool && !isWorkspaceDiscovery && !hostToolNames.has(call.name) && !isManagedTool && !workspaceToolNames.has(call.name)
          && !bundledToolNames.has(call.name) && call.name !== skillResourceToolName && !call.name.startsWith('mcp__')
          && !(timelineEnabled && call.name.startsWith('timeline_'))) return next();
      if (isManagedTool) managedApprovals.set(call, managedHostTools);
      if (isWorkspaceDiscovery) {
        const directory = await root.workingDirectory.ensure(call.agent, call.signal);
        const request = prepareWorkspaceDiscovery(call, directory, workspace);
        discoveryApprovals.set(call, request);
        await root.sessionPersistence.checkpoint(call.agent.session.id);
        return { kind: 'ask', reason: request.reason };
      }
      const requestedPath = isWorkspaceTool ? validateWorkspacePath(call.arguments?.path) : undefined;
      const argument = call.name === 'bash' ? call.arguments?.command
        : call.name === skillResourceToolName ? call.arguments?.path : call.arguments?.file_path;
      let scriptInput;
      if (isManagedTool && call.name.startsWith('host_javascript_plugin_')) {
        scriptInput = call.arguments?.stdin;
        if (typeof scriptInput !== 'string' || Buffer.byteLength(scriptInput) > 32 * 1024) {
          return { kind: 'deny', reason: 'Give the local JavaScript tool at most 32 KiB of text input.' };
        }
      }
      const alarmRequest = call.name === 'host_workspace_alarms' ? JSON.stringify(call.arguments, null, 2) : undefined;
      if (alarmRequest !== undefined && Buffer.byteLength(alarmRequest) > 2 * 1024) {
        return { kind: 'deny', reason: 'The alarm request is too large to review.' };
      }
      await root.sessionPersistence.checkpoint(call.agent.session.id);
      const reason = alarmRequest !== undefined ? `Workspace alarm request (weekly times are device local):\n${alarmRequest}`
        : scriptInput !== undefined ? `Input to ${call.name}:\n${JSON.stringify(scriptInput)}`
        : requestedPath !== undefined ? `Allow reading the workspace file ${JSON.stringify(requestedPath)}?`
        : typeof argument === 'string' ? `Allow ${call.name} with ${JSON.stringify(argument.slice(0, 256))}?`
        : `Allow this use of ${call.name}?`;
      return { kind: 'ask', reason };
    });
    root.tools.register({
      name: workspaceTool,
      description: 'Read a UTF-8 text file using a path relative to the app workspace. Requires explicit approval for each read.',
      parameters: {
        type: 'object', properties: { path: { type: 'string' } }, required: ['path'], additionalProperties: false,
      },
      output: { schema: { type: 'string' }, render: (_arguments, text) => [{ type: 'text', text }] },
      execute: async (args, { agent, signal }) => {
        await root.sessionPersistence.checkpoint(agent.session.id);
        const directory = await canonicalDirectory(await root.workingDirectory.ensure(agent, signal));
        if (!contains(workspace, directory)) throw new Error('Directory is outside the workspace');
        return readWorkspaceText(directory, args?.path, signal);
      },
    });
    await mountMobilePresets(root, discoveryApprovals);

    root.on('schedule/resolve-agent', async (sessionId, next) => {
      if (closing) throw new Error('Runtime is closing');
      if (isHeadlessSession(sessionId)) throw new Error('Use the one-shot runner for this session');
      await validateScheduleTarget(root, workspace, sessionId);
      if (closing) throw new Error('Runtime is closing');
      return next();
    });
    root.on('schedule/changed', () => transport.notify('schedule.changed', {}));
    reading = observeSessionReading(root, (method, params) => transport.notify(method, params));
    sdk = new HarnessSdkJsonRpcServer(root, transport);
    recovery = sessionRecovery(root, sessionId => sdk.handleRequest('session/resume', { sessionId }));
  } catch (error) {
    await root.fiber.dispose();
    throw error;
  }

  async function initialize(params) {
    if (initialized || initializing) throw new Error('Runtime has already been initialized or is initializing');
    initializing = true;
    let adapter;
    let timeline;
    const toolDisposers = [];
    try {
      const { cwd, provider, model, baseURL, apiKey, tools, acpMcpEndpoints, acpBundledMcpServers, inputModalities, applicationDataDirectory, enableTimeline = false, ...options } = params;
      if (typeof enableTimeline !== 'boolean') throw new Error('enableTimeline must be a boolean');
      if (enableTimeline && options.approvalRequests !== true) throw new Error('Timeline requires tool approvals');
      const definitions = validateHostTools(tools);
      const localPrograms = authorizeBundledMcpPrograms(bundledMcpPrograms, acpBundledMcpServers);
      const mcpPolicy = compileAcpMcpPolicy(acpMcpEndpoints, localPrograms);
      const endpoints = [...(acpMcpEndpoints ?? [])];
      if (localPrograms.size && options.approvalRequests !== true) throw new Error('Bundled MCP tools need approvalRequests enabled');
      if (definitions.length > 0 && options.approvalRequests !== true) {
        throw new Error('Host tools need approvalRequests enabled');
      }
      if (typeof model !== 'string' || model.trim().length === 0) throw new Error('A model is required');
      if (typeof apiKey !== 'string' || apiKey.length === 0) throw new Error('A model API key is required');
      workspace = await canonicalDirectory(cwd);
      if (contains(workspace, dataDirectory) || contains(dataDirectory, workspace)) {
        throw new Error('Workspace and private runtime data must use separate directories');
      }
      if (baseURL !== undefined) {
        const url = new URL(baseURL);
        const loopback = url.hostname === '127.0.0.1' || url.hostname === '[::1]';
        if ((url.protocol !== 'https:' && !(url.protocol === 'http:' && loopback)) ||
            url.username || url.password || url.hash || url.search) {
          throw new Error('Use an HTTPS model endpoint or a loopback HTTP endpoint');
        }
      }
      rebaseWorkspace = await sandboxWorkspaceRebase(applicationDataDirectory, workspace, dataDirectory);
      credential = apiKey;
      adapter = await mountProvider(root, { provider, model, baseURL, credentialRef, inputModalities });
      for (const definition of definitions) {
        toolDisposers.push(registerHostTool(root, transport, definition));
        hostToolNames.add(definition.name);
      }
      if (enableTimeline) {
        const plugin = await import('@deepseek-ai/dsh-timeline');
        timeline = await root.plugin(plugin, { allowTodo: true, reportsEnabled: false });
      }
      const result = await sdk.handleRequest('initialize', {
        ...options, cwd: workspace, provider, model,
        approvalRequests: options.approvalRequests === true,
      });
      if (!await root.sessionPersistence.finishPendingPurges().catch(() => false)) {
        root.logger.warn('Some deleted session images are still pending cleanup');
      }
      modelRoute = { provider, model };
      approvalsEnabled = options.approvalRequests === true;
      validateMcpServers = mcpPolicy;
      approvedMcpEndpoints = endpoints;
      approvedMcpPrograms = localPrograms;
      timelineEnabled = enableTimeline;
      initialized = true;
      schedule = mountMobileSchedule(root, dataDirectory, workspace).catch(() => {
        transport.notify('schedule.changed', { available: false });
        return undefined;
      });
      return result;
    } catch (error) {
      for (const dispose of toolDisposers.reverse()) dispose();
      hostToolNames.clear();
      await timeline?.dispose();
      await adapter?.dispose();
      credential = undefined;
      workspace = undefined;
      rebaseWorkspace = snapshot => snapshot;
      throw error;
    } finally {
      initializing = false;
    }
  }

  async function history(params) {
    const { sessionId, offset = 0, limit = 100 } = params;
    if (!Number.isSafeInteger(offset) || offset < 0 || !Number.isSafeInteger(limit) || limit < 1 || limit > 200) {
      throw new Error('Invalid history offset or limit');
    }
    await root.sessionPersistence.checkpoint(sessionId);
    const log = await root.sessionPersistence.open(sessionId, 'read');
    try {
      const { events } = await log.read(offset, limit);
      return { events, nextOffset: offset + events.length };
    } finally {
      await log.close();
    }
  }

  function withScheduleWrite(operation) {
    const run = scheduleWrites.then(operation);
    scheduleWrites = run.catch(() => {});
    return run;
  }

  async function checkTrashReferences(sessionId, deleting = false) {
    if (root.sessions.get(sessionId)) throw new Error('Close this session before moving it');
    for (const session of root.sessions.list()) {
      let header = session.header;
      const visited = new Set();
      while (header?.origin === 'subagent' && header.parentSession && !visited.has(header.id)) {
        visited.add(header.id);
        const parent = header.parentSession;
        if (parent === sessionId) throw new Error('Close the active child sessions before moving this session');
        header = root.sessions.get(parent)?.header ?? (await root.sessionPersistence.stat(parent))?.header;
      }
    }

    const service = await schedule;
    if (!service) throw new Error('Schedule storage must be available before moving a session to trash');
    let offset = 0;
    for (;;) {
      const page = await service.dispatch('list', { offset, limit: 500 });
      if (page.items.some(({ target, involvedSessionIds }) => target.sessionId === sessionId ||
          (deleting && involvedSessionIds.includes(sessionId)))) {
        throw new Error(deleting ? 'Remove schedules linked to this session before permanently deleting it'
          : 'Retarget or remove schedules that use this session before moving it to trash');
      }
      offset += page.items.length;
      if (offset >= page.total || page.items.length === 0) return;
    }
  }

  function validateArchive(archive) {
    if (!archive || archive.format !== portableSessionFormat || (archive.version !== 1 && archive.version !== 2)) {
      throw new Error('Unsupported session archive');
    }
    const source = archive.header;
    const isSide = source?.origin === 'side' && source.isSeeded === true && source.parentSession !== undefined;
    if (!source || (source.origin !== undefined && !isSide) ||
        (source.agentPreset !== undefined && !isMobilePreset(source.agentPreset)) ||
        typeof source.isSeeded !== 'boolean' || !Array.isArray(archive.events)) {
      throw new Error('Expected a supported root session archive');
    }
    const { id, version, createdAt, isSeeded, parentSession, agentPreset } = source;
    const { inheritedEventCount } = archive;
    validateSessionId(id);
    if (parentSession !== undefined) validateSessionId(parentSession);
    if (!Number.isSafeInteger(inheritedEventCount) || inheritedEventCount < 0 ||
        inheritedEventCount > archive.events.length || (!isSeeded && inheritedEventCount !== 0)) {
      throw new Error('Invalid inherited session event count');
    }
    const header = materializeCreateHeader({ id, version, createdAt, cwd: workspace, isSeeded,
      ...(agentPreset !== undefined ? { agentPreset } : {}),
      ...(parentSession ? { parentSession } : {}), ...(isSide ? { origin: 'side' } : {}) });
    assertVersion(header);
    // The historical transcript is retained. Effective directory changes must
    // stay in the receiver's workspace, even when the export came from a different device.
    assertContiguous(id, archive.events, 0);
    validateStoredEvents(header, archive.events);
    const events = archive.events.map(event => event.type === 'working-directory/change' || event.type === 'workspace-root/change'
      ? { ...event, type: 'workspace-root/change', data: { cwd: workspace } } : event);
    validateSessionLog(header, events, inheritedEventCount, undefined, root.sessions.messageProjections);
    return { header, events, inheritedEventCount };
  }

  async function openAcp() {
    if (!initialized || closing) throw new Error('Initialize the runtime before opening an ACP connection');
    if (updatingMcp) throw new Error('The host is updating MCP authorization');
    if (acpConnection) throw new Error('An ACP connection is already open');
    const opening = createAcpBridge(root, modelRoute).then(bridge => {
      const relay = new AcpMcpRelay();
      const bundled = new BundledMcpLease();
      let disposal;
      return {
        ...bridge,
        async connectMcp(servers) {
          const http = await relay.connect(servers.filter(server => !server.program));
          let index = 0;
          return servers.map(server => {
            const target = server.program ? bundled.connect(server) : http[index++];
            return server._meta ? { ...target, _meta: server._meta } : target;
          });
        },
        close() {
          return disposal ??= Promise.allSettled([relay.close(), bundled.close(), bridge.close()]).then(results => {
            const error = results.find(result => result.status === 'rejected');
            if (error) throw error.reason;
          }).finally(() => {
            if (acpConnection === opening) acpConnection = undefined;
          });
        },
      };
    });
    acpConnection = opening;
    try {
      return await opening;
    } catch (error) {
      if (acpConnection === opening) acpConnection = undefined;
      throw error;
    }
  }

  async function prepareAcpFrame(frame) {
    if (!frame.method?.startsWith('session/')) return frame;
    let params = frame.params;
    if (!params || typeof params !== 'object' || Array.isArray(params)) return frame;
    if (isHeadlessSession(params.sessionId)) throw new Error('Use the one-shot runner for this session');
    if (Object.hasOwn(params, 'cwd') && !(frame.method === 'session/list' && params.cwd === null)) {
      if (typeof params.cwd !== 'string' || !isAbsolute(params.cwd)) {
        throw new Error('Use an absolute path in the app workspace');
      }
      const directory = await canonicalDirectory(params.cwd);
      if (!contains(workspace, directory)) throw new Error('Directory is outside the workspace');
      params = { ...params, cwd: directory };
    }
    if (!Object.hasOwn(params, 'mcpServers')) return { ...frame, params };
    const servers = validateMcpServers(params.mcpServers);
    if (!servers.length) return { ...frame, params: { ...params, mcpServers: [] } };
    if (servers.some(server => server._meta)) {
      if (!acpMcpOnDemandAvailable) throw new Error('This embedded ACP build does not support on-demand MCP tools');
      if (!approvalsEnabled) throw new Error('On-demand MCP tools need approvalRequests enabled');
    }
    if (!acpConnection || updatingMcp) throw new Error('MCP authorization changed; reopen the ACP connection');
    const mcpServers = await (await acpConnection).connectMcp(servers);
    return { ...frame, params: { ...params, mcpServers } };
  }

  async function updateAcpMcpAuthorization(endpoints, programs) {
    if (updatingMcp) throw new Error('The host is updating MCP authorization');
    if (!Array.isArray(endpoints)) throw new Error('Allowed MCP endpoints must be an array');
    if (programs.size && !approvalsEnabled) throw new Error('Bundled MCP tools need approvalRequests enabled');
    const policy = compileAcpMcpPolicy(endpoints, programs);
    updatingMcp = true;
    validateMcpServers = policy;
    approvedMcpEndpoints = [...endpoints];
    approvedMcpPrograms = programs;
    try {
      if (acpConnection) await (await acpConnection).close();
      return {};
    } finally {
      updatingMcp = false;
    }
  }

  function replaceManagedHostTools({ expectedRevision, revision, tools }) {
    if (!approvalsEnabled) throw new Error('Managed host tools need approvalRequests enabled');
    if (typeof revision !== 'string' || !/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(revision) || !Array.isArray(tools)) {
      throw new Error('Provide a host tool revision and an array of definitions');
    }
    const definitions = validateHostTools(tools);
    if (definitions.length + hostToolNames.size > 32 || definitions.some(tool => hostToolNames.has(tool.name))) {
      throw new Error('Managed host tools must fit alongside the original registrations');
    }
    const previous = managedHostTools;
    if (expectedRevision !== previous.revision) throw new Error('The managed host tools changed. Retry the update.');
    if (revision === previous.revision) throw new Error('Use a new host tool revision');
    const install = (version, items) => {
      const disposers = [];
      const registration = { revision: version, definitions: items, disposers, names: new Set(items.map(item => item.name)) };
      try {
        for (const item of items) {
          disposers.push(registerHostTool(root, transport, item, {
            revision: version,
            isCurrent: execution => managedHostTools === registration && managedApprovals.get(execution) === registration,
          }));
        }
      } catch (error) {
        for (const dispose of disposers.reverse()) dispose();
        throw error;
      }
      return registration;
    };
    for (const dispose of previous.disposers.reverse()) dispose();
    try {
      managedHostTools = install(revision, definitions);
    } catch (error) {
      managedHostTools = install(previous.revision, previous.definitions);
      throw error;
    }
    return { revision };
  }

  return {
    openAcp,
    prepareAcpFrame,
    async dispatch(method, params) {
      if (method === 'runtime/info') {
        return { protocolVersion: 1, nodeVersion: process.versions.node,
          mobileVersion: process.versions.mobile ?? null, platform: process.platform };
      }
      if (method === 'runtime/feature-support') return featureSupport(timelineEnabled, acpMcpOnDemandAvailable,
        root.ptcRuntime.enabled, root.ptcRuntime.retained.enabled, root.ptcRuntime.scoped.enabled);
      if (method === 'runtime/acp-mcp/import/preview') return previewMcpConfiguration(params);
      if (method === 'initialize') return initialize(params);
      if (method === 'host/reply') return transport.reply(params);
      if (!initialized) throw new Error('Runtime must be initialized');
      if (method === 'runtime/ptc/enable') {
        if (Object.entries(params).some(([key, value]) => key !== 'bridgeId' &&
            (!['supportsRetainedPrograms', 'supportsScopedPrograms'].includes(key) || typeof value !== 'boolean'))) {
          throw new Error('Provide the mobile program bridge identifier and supported capabilities');
        }
        if (!approvalsEnabled) throw new Error('Mobile programs require approvalRequests enabled');
        root.ptcRuntime.enable(params.bridgeId, params);
        return {};
      }
      if (method === 'runtime/ptc/disable') {
        if (Object.keys(params).length !== 1) throw new Error('Provide the mobile program bridge identifier');
        await root.ptcRuntime.disable(params.bridgeId);
        return {};
      }
      if (method === 'runtime/ptc/reset') {
        if (Object.keys(params).length !== 2 || typeof params.sessionId !== 'string' || params.sessionId.length === 0) {
          throw new Error('Provide the bridge identifier and a retained Mobile PTC conversation');
        }
        root.ptcRuntime.requireBridge(params.bridgeId);
        if (!root.ptcRuntime.retained.enabled) throw new Error('The retained mobile program bridge is unavailable');
        await resetMobileProgram(root, params.sessionId);
        return {};
      }
      if (method === 'runtime/ptc/invoke') return root.ptcRuntime.invoke(params);
      if (mobilePresetMethods.has(method)) {
        if (isHeadlessSession(params.sessionId)) throw new Error('Choose an interactive conversation');
        return handleMobilePreset(root, method, params);
      }
      if (method === 'runtime/model-input') {
        const { inputModalities } = await root.llm.resolveModelInfo(modelRoute.provider, modelRoute.model);
        return { inputModalities };
      }
      if (method === 'runtime/execution-capabilities') {
        return {
          nodeVersion: process.versions.node,
          bundledNodePrograms: bundledNodeProgramNames,
          shellCommands: workspaceShellCommands,
          terminalCommands: workspaceTerminalCommands,
          workspaceTools: [...workspaceToolNames, workspaceTool],
        };
      }
      if (method === 'runtime/acp-mcp/update') return updateAcpMcpAuthorization(params.endpoints, approvedMcpPrograms);
      if (method === 'runtime/managed-host-tools/status') return { revision: managedHostTools.revision };
      if (method === 'runtime/managed-host-tools/replace') return replaceManagedHostTools(params);
      if (method === 'runtime/acp-mcp/bundled/info') {
        return { programs: [...bundledMcpPrograms.values()].map(({ id, title }) => ({ id, title, approved: approvedMcpPrograms.has(id) })) };
      }
      if (method === 'runtime/acp-mcp/bundled/update') {
        if (!Object.hasOwn(params, 'ids')) throw new Error('Provide approved app-bundled MCP program IDs');
        return updateAcpMcpAuthorization(approvedMcpEndpoints, authorizeBundledMcpPrograms(bundledMcpPrograms, params.ids));
      }
      if (method === 'terminal/run') return terminal.run(workspace, params);
      if (method === 'terminal/cancel') return terminal.cancel(params.runId);
      if (method.startsWith('offline-packages/')) return offlinePackages.dispatch(method.slice('offline-packages/'.length), params);
      if (method.startsWith('official-cli/headless/')) {
        const action = method.slice('official-cli/headless/'.length);
        if (!approvalsEnabled) {
          if (action === 'info' && Object.keys(params).length === 0) return { available: false };
          throw new Error('The one-shot runner requires host tool approvals');
        }
        return officialHeadless.dispatch(action, params);
      }
      if (method.startsWith('official-cli/')) return officialCLI.dispatch(method.slice('official-cli/'.length), params);
      if (method.startsWith('ds-bot/group/')) return dispatchDSBotRouting(method.slice('ds-bot/group/'.length), params);
      if (method.startsWith('schedule/')) {
        const run = async () => {
          const service = await schedule;
          if (!service) throw new Error('Schedule storage is unavailable');
          return service.dispatch(method.slice('schedule/'.length), params);
        };
        return method === 'schedule/create' || method === 'schedule/edit' ? withScheduleWrite(run) : run();
      }
      if (method.startsWith('plugins/')) return bundledPlugins.dispatch(method.slice('plugins/'.length), params);
      if (method === 'skills/list') return { skills: await root.skills.list({ cwd: workspace }) };
      if (method.startsWith('skills/')) return skillPackages.dispatch(method.slice('skills/'.length), params);
      if (method === 'session/list') {
        return { sessions: await root.sessionPersistence.list() };
      }
      if (method === 'session/trash/list') return { sessions: await root.sessionPersistence.listTrash() };
      if (method === 'session/trash/candidates') {
        const candidates = await root.sessionPersistence.listTrashCandidates();
        return { sessions: candidates.filter(session => !root.sessions.get(session.sessionId)) };
      }
      if (method === 'session/trash/move') {
        const { sessionId } = params;
        return withScheduleWrite(() => root.sessionPersistence.moveSession(sessionId, true,
          () => checkTrashReferences(sessionId)));
      }
      if (method === 'session/trash/restore') return root.sessionPersistence.moveSession(params.sessionId, false);
      if (method === 'session/trash/purge') {
        const { sessionId, confirmSessionId, expectedEventCount } = params;
        validateSessionId(sessionId);
        if (confirmSessionId !== sessionId) throw new Error('Confirm the exact session before permanent deletion');
        if (expectedEventCount !== undefined && (!Number.isSafeInteger(expectedEventCount) || expectedEventCount < 0)) {
          throw new Error('Invalid confirmed session event count');
        }
        return withScheduleWrite(async () => {
          const result = await root.sessionPersistence.purgeSession(sessionId, expectedEventCount,
            () => checkTrashReferences(sessionId, true));
          reading.forget(sessionId);
          return result;
        });
      }
      if (method === 'session/import') {
        const value = validateArchive(params.archive);
        return root.sessionPersistence.import(value, () => restoreArchiveImages(root.attachments, params.archive, value.events));
      }
      if (method === 'session/import-deepseek') {
        return importDeepSeekHistory(params.data, workspace, root.sessionPersistence, root.attachments);
      }
      if (method === 'session/preview-deepseek-branches') return previewDeepSeekHistoryBranches(params.data);
      if (method === 'session/import-deepseek-branches') {
        return importDeepSeekHistory(params.data, workspace, root.sessionPersistence, root.attachments,
          { sourceDigest: params.sourceDigest, selections: params.selections });
      }
      validateSessionId(params.sessionId);
      if (method === 'session/export') {
        await root.sessionPersistence.checkpoint(params.sessionId);
        const limit = 14 * 1024 * 1024;
        const journal = await root.sessionPersistence.export(params.sessionId);
        const archive = await appendArchiveImages(root.attachments, journal, limit);
        if (Buffer.byteLength(JSON.stringify(archive)) > limit) {
          throw new Error('The session archive exceeds the 14 MiB transfer limit');
        }
        return { archive };
      }
      if (method === 'session/history') return history(params);
      if (method === 'session/timeline') {
        if (!timelineEnabled) throw new Error('Enable Timeline when initializing the workspace');
        const { sessionId } = params;
        await root.sessionPersistence.checkpoint(sessionId);
        const subject = root.sessions.get(sessionId) ?? await root.sessionData.open(sessionId, { mode: 'read' });
        const { asOfSeq, meta, values } = root.sessionProjections.getProjections(subject, ['timeline']);
        return { asOfSeq, projection: values.timeline, stopped: meta.timeline?.error === true };
      }
      if (method === 'session/side/create') {
        if (isHeadlessSession(params.sessionId)) throw new Error('Choose an interactive conversation');
        return withScheduleWrite(() => createSideSession(root, workspace, params));
      }
      if (method === 'session/side/rename') return withScheduleWrite(() => renameSideSession(root, params.sessionId, params.title));
      if (method === 'session/recovery/get' || method === 'session/recovery/continue') {
        if (isHeadlessSession(params.sessionId)) throw new Error('Use the one-shot runner for this session');
        return method === 'session/recovery/get' ? recovery.get(params.sessionId)
          : withScheduleWrite(() => recovery.submit(params.sessionId, params.turn));
      }
      if (method === 'session/reading/get') return reading.get(params.sessionId);
      if (method === 'session/reading/mark') {
        return withScheduleWrite(() => reading.mark(params.sessionId, params.action, params.throughTurn));
      }
      if (isHeadlessSession(params.sessionId) && (method === 'session/prompt' || method === 'session/query' ||
          method === 'session/working-directory/set' || liveInputMethods.has(method))) {
        throw new Error('Use the one-shot runner for this session');
      }
      if (liveInputMethods.has(method)) {
        const agent = root.agents.get(params.sessionId);
        if (!agent || agent.session.header.origin === 'subagent') throw new Error('Root session is not active');
        const update = () => handleLiveInput(agent, method, params);
        const result = method === 'session/input/update' && params.action === 'steer'
          ? root.sessionPersistence.batchEvents(params.sessionId, update) : update();
        if (method !== 'session/input/list') await root.sessionPersistence.checkpoint(params.sessionId);
        return result;
      }
      if (method === 'session/cancel' || method === 'session/status/get') {
        if (method === 'session/cancel' && officialHeadless.cancel(params.sessionId)) return {};
        const agent = root.agents.get(params.sessionId);
        if (!agent || agent.session.header.origin === 'subagent') throw new Error('Root session is not active');
        if (method === 'session/status/get') return { status: agent.status };
        agent.cancel({ kind: 'user' }, { keepInbox: params.keepQueuedInput === true });
        await root.sessionPersistence.checkpoint(params.sessionId);
        return {};
      }
      if (method === 'session/prompt' || method === 'session/query' || method === 'session/wait') {
        const images = Array.isArray(params.contentBlocks) ? params.contentBlocks.filter(block => block?.type === 'image') : [];
        if (images.length > 0) {
          if (images.some(block => !Object.hasOwn(block, 'data'))) throw new Error('Upload image data with the prompt');
          const route = root.agents.get(params.sessionId)?.model.current() ?? modelRoute;
          const { inputModalities } = await root.llm.resolveModelInfo(route.provider, route.model);
          if (!inputModalities?.includes('image')) throw new Error('The active model does not accept image input');
        }
        const result = await sdk.handleRequest(method, params);
        await root.sessionPersistence.checkpoint(params.sessionId);
        return result;
      }
      if (method === 'session/working-directory/set') {
        if (typeof params.path !== 'string') throw new Error('A workspace path is required');
        const { cwd } = await sdk.handleRequest('session/working-directory/get', { sessionId: params.sessionId });
        const directory = await canonicalDirectory(resolve(cwd, params.path));
        if (!contains(workspace, directory)) throw new Error('Directory is outside the workspace');
        params = { ...params, path: directory };
      }
      if (allowedMethods.has(method)) return sdk.handleRequest(method, params);
      throw new Error('Unknown runtime method');
    },
    close() {
      return closing ??= (async () => {
        try {
          if (acpConnection) await (await acpConnection).close();
          await Promise.all([terminal.close(), offlinePackages.close(), officialCLI.close(), officialHeadless.close()]);
          try {
            await (await schedule)?.close();
          } finally {
            await sdk.shutdown();
          }
        } finally {
          try {
            try {
              await skillPackages.close();
            } finally {
              await bundledPlugins.close();
            }
          } finally {
            credential = undefined;
            await root.fiber.dispose();
          }
        }
      })();
    },
  };
}
