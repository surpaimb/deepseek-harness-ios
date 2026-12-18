import Loader from '@deepseek-ai/cordis-plugin-loader';
import AgentPresetRegistry from '@deepseek-ai/dsh-agent-preset-registry';
import { NativeToolRegistry } from '@deepseek-ai/dsh-tool-registry-native';
import { PtcToolRegistry } from '@deepseek-ai/dsh-tool-registry-ptc';
import { registerWorkspaceDiscovery } from './execution/workspace-discovery.mjs';
import { mobileProgramTool, mobileProgramTools } from './mobile-program-runtime.mjs';

const standardId = 'mobile-standard';
const conversationId = 'mobile-chat';
const chatPlugin = 'dsh-ios-conversation-tools';
const programId = 'mobile-ptc';
const programPlugin = 'dsh-ios-program-tools';
const retainedProgramId = 'mobile-ptc-repl';
const retainedProgramPlugin = 'dsh-ios-retained-program-tools';
const scopedProgramId = 'mobile-ptc-scoped';
const scopedProgramPlugin = 'dsh-ios-scoped-program-tools';
const retainedProgramControl = 'mobileRetainedProgramControl';
const methods = new Set(['runtime/presets/list', 'session/preset/get', 'session/preset/select']);

class ConversationTools extends NativeToolRegistry {
  get() { return undefined; }
  getAll() { return []; }
}

const conversation = {
  inject: ['tools'],
  apply(ctx) {
    // Restrict inherited tool guidance as well as calls, including registrations added later.
    ctx.tools.restrict({ allow: [] });
    ctx.tools.setRoot(new ConversationTools());
  },
};

class MobileProgramTools extends PtcToolRegistry {
  include(registrations) {
    return super.include({
      get: (name, scope) => mobileProgramTools.includes(name) ? registrations.get(name, scope) : undefined,
      getAll: scope => registrations.getAll(scope).filter(tool => mobileProgramTools.includes(tool.name)),
    });
  }
  get(name) { return this.runner.enabled ? super.get(name) : undefined; }
  getAll() { return this.runner.enabled ? super.getAll() : []; }
}

function mobileProgram(discoveryApprovals, provider) {
  return {
    inject: ['tools', 'systemPrompt', 'ptcRuntime', 'fs'],
    apply(ctx) {
      ctx.tools.restrict({ allow: [mobileProgramTool] });
      const runner = provider ? ctx.ptcRuntime[provider] : ctx.ptcRuntime;
      const registry = new MobileProgramTools(ctx, { name: 'run_code', runtime: runner,
        config: { maxParallelSubCalls: 1 } });
      registry.runner = runner;
      registerWorkspaceDiscovery(registry, ctx, discoveryApprovals);
      registry.mountRoot();
      if (runner.retainsState) ctx.provide(retainedProgramControl, { reset: agent => registry.reset(agent) });
    },
  };
}

const definitions = [
  { id: standardId, name: 'Mobile Standard', description: 'Tools approved for the app workspace.', order: 1, plugins: [] },
  { id: conversationId, name: 'Mobile Chat', description: 'Conversation without model tool calls.', order: 2,
    plugins: [{ id: chatPlugin, name: `cordis:${chatPlugin}` }] },
  { id: programId, name: 'Mobile PTC', description: 'Isolated programs with approved workspace reads, listings, and text search.', order: 3,
    plugins: [{ id: programPlugin, name: `cordis:${programPlugin}` }] },
  { id: retainedProgramId, name: 'Mobile PTC REPL', description: 'Isolated programs with approved workspace access and temporary conversation state.', order: 4,
    plugins: [{ id: retainedProgramPlugin, name: `cordis:${retainedProgramPlugin}`, isolate: { [retainedProgramControl]: true } }] },
  { id: scopedProgramId, name: 'Mobile PTC Scoped', description: 'TypeScript cells with session-scoped declarations and approved workspace access.', order: 5,
    plugins: [{ id: scopedProgramPlugin, name: `cordis:${scopedProgramPlugin}`, isolate: { [retainedProgramControl]: true } }] },
];

export function isMobilePreset(id) {
  return definitions.some(preset => preset.id === id);
}

class MobilePresetRegistry extends AgentPresetRegistry {
  presetForSession(session) {
    const id = super.presetForSession(session);
    // Archives received before mobile preset support may retain foreign
    // selection events. Keep their transcript and restore the mobile default.
    return isMobilePreset(id) ? id : null;
  }
}

/** Compose only shipped declarations. Loader has no writable profile or host-supplied entries. */
export async function mountMobilePresets(root, discoveryApprovals) {
  await root.plugin(Loader);
  root.loader.builtins[chatPlugin] = conversation;
  root.loader.builtins[programPlugin] = mobileProgram(discoveryApprovals);
  root.loader.builtins[retainedProgramPlugin] = mobileProgram(discoveryApprovals, 'retained');
  root.loader.builtins[scopedProgramPlugin] = mobileProgram(discoveryApprovals, 'scoped');
  await root.plugin(MobilePresetRegistry, { default: standardId });
  for (const definition of definitions) await root.agentPresets.register(definition);
  for (const { id, broken } of await root.agentPresets.list()) {
    if (broken !== undefined) throw new Error(`Failed to compose mobile preset ${id}: ${broken}`);
  }

  // The SDK server composes its own Agents. Apply the same selection when
  // another official entry point, such as ACP, opens a root session.
  root.on('agent/created', async ({ agent }) => {
    const registry = root.agentPresets;
    if (agent.session.header.origin === 'subagent' || registry.composedPreset(agent.ctx) !== undefined) return;
    await registry.mount(agent.ctx, registry.presetForSession(agent.session) ?? undefined);
  });
}

export { methods as mobilePresetMethods };

function isSelectableProgramPreset(root, id) {
  if (id === programId) return root.ptcRuntime.enabled;
  if (id === retainedProgramId) return root.ptcRuntime.retained.enabled;
  if (id === scopedProgramId) return root.ptcRuntime.scoped.enabled;
  return true;
}

export async function resetMobileProgram(root, sessionId) {
  const agent = root.agents.get(sessionId);
  const registry = root.agentPresets;
  const preset = agent && registry.composedPreset(agent.ctx);
  if (!agent || agent.session.header.origin === 'subagent' || (preset !== retainedProgramId && preset !== scopedProgramId)) {
    throw new Error('Open a root conversation using Mobile PTC REPL or Mobile PTC Scoped to reset its environment');
  }
  const control = registry.serviceFor(agent, retainedProgramControl);
  if (!control) throw new Error('The Mobile PTC REPL environment control is unavailable');
  await control.reset(agent);
}

export async function handleMobilePreset(root, method, params) {
  const registry = root.agentPresets;
  if (method === 'runtime/presets/list') {
    if (Object.keys(params).length !== 0) throw new Error('The preset list takes no parameters');
    const exported = await registry.remoteExportList();
    return { ...exported, presets: exported.presets.filter(({ id }) => isSelectableProgramPreset(root, id)) };
  }
  const { sessionId, presetId } = params;
  if (typeof sessionId !== 'string' || sessionId.length === 0) throw new Error('Choose a conversation');
  if (method === 'session/preset/select') {
    if (Object.keys(params).length !== 2 || !isMobilePreset(presetId) ||
        !isSelectableProgramPreset(root, presetId)) throw new Error('Choose a supported mobile preset');
    const agent = root.agents.get(sessionId);
    if (!agent || agent.session.header.origin === 'subagent') throw new Error('Open the root conversation before selecting a preset');
    if (agent.status !== 'idle') throw new Error('Wait for the conversation to become idle');
    // The Agent holds new prompts until the scope switch and its journal event commit.
    await agent.runMaintenance(async signal => {
      signal.throwIfAborted();
      await registry.select(agent, presetId);
      await root.sessionPersistence.checkpoint(sessionId);
    });
  } else if (Object.keys(params).length !== 1) {
    throw new Error('Choose a conversation');
  }
  await root.sessionPersistence.checkpoint(sessionId);
  const session = root.sessions.get(sessionId) ?? await root.sessionData.open(sessionId, { mode: 'read' });
  if (session.header.origin === 'subagent') throw new Error('Choose a root conversation');
  const { values, meta } = root.sessionProjections.getProjections(session, ['agentPreset', 'agentPresetSelectable']);
  if (meta.agentPreset?.error || meta.agentPresetSelectable?.error) throw new Error('The saved preset could not be read');
  return { presetId: isMobilePreset(values.agentPreset) ? values.agentPreset : registry.defaultId,
    selectable: values.agentPresetSelectable === true && root.agents.get(sessionId)?.status !== 'running' };
}
