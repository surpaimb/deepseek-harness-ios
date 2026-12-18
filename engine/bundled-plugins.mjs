import { randomUUID } from 'node:crypto';
import { readFile, rename, rm, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import {
  exportReviewedGalleryZIP, inspectReviewedImageCanvas, inspectReviewedPlugin, readReviewedPlugins, searchReviewedImageInspiration,
} from './execution/reviewed-plugins.mjs';

const overview = {
  id: 'workspace-overview',
  version: '1.0.0',
  description: 'Summarize the files and folders in the active workspace.',
  tools: ['workspace_overview'],
  skill: {
    name: 'workspace-overview',
    source: 'app-bundle:workspace-overview',
    description: 'Summarize what is in the workspace without reading any file contents.',
    content: 'Call workspace_overview to count workspace entries, then report the count to the user. Ask before reading any file contents.',
  },
};
export const bundledToolNames = new Set(overview.tools);

const mutations = new Set(['install', 'enable', 'disable', 'upgrade', 'uninstall']);
const reviewParameters = new Map([
  ['inspect', ['id']], ['gallery-zip', ['id', 'images']], ['image-canvas', ['id', 'snapshot']], ['image-inspiration', ['id', 'search']],
]);

async function readState(path) {
  let document;
  try {
    document = JSON.parse(await readFile(path, 'utf8'));
  } catch (error) {
    if (error.code === 'ENOENT') return new Map();
    throw error;
  }
  if (document?.format !== 1 || !Array.isArray(document.plugins)) throw new Error('Invalid bundled plug-in state');
  const plugins = new Map();
  for (const entry of document.plugins) {
    if (!entry || typeof entry.id !== 'string' || typeof entry.version !== 'string' ||
        typeof entry.enabled !== 'boolean' || plugins.has(entry.id)) {
      throw new Error('Invalid bundled plug-in entry');
    }
    plugins.set(entry.id, entry);
  }
  return plugins;
}

async function saveState(path, plugins) {
  const temporary = `${path}.${randomUUID()}.tmp`;
  try {
    await writeFile(temporary, JSON.stringify({ format: 1, plugins: [...plugins.values()] }), { flag: 'wx', mode: 0o600 });
    await rename(temporary, path);
  } finally {
    await rm(temporary, { force: true });
  }
}

function mountOverview(context) {
  let enabled = true;
  const removeTool = context.tools.register({
    name: overview.tools[0],
    description: overview.description,
    parameters: { type: 'object', additionalProperties: false },
    output: { schema: { type: 'string' }, render: (_arguments, text) => [{ type: 'text', text }] },
    async execute(_arguments, { agent, signal }) {
      if (!enabled) throw new Error('The workspace overview plug-in was disabled');
      const cwd = await context.workingDirectory.ensure(agent, signal);
      const target = await context.fs.resolve('.', { cwd, signal });
      if (!enabled) throw new Error('The workspace overview plug-in was disabled');
      const entries = await context.fs.listDir(target, signal);
      if (!enabled) throw new Error('The workspace overview plug-in was disabled');
      return `Workspace entries: ${entries.length}`;
    },
  });
  let removeSkill;
  try {
    removeSkill = context.skills.register(overview.skill);
  } catch (error) {
    removeTool();
    throw error;
  }
  return () => {
    enabled = false;
    removeSkill();
    removeTool();
  };
}

export async function openBundledPlugins(context, dataDirectory, { listTrash, reviewedBundle } = {}) {
  const path = join(dataDirectory, 'bundled-plugins.json');
  const reviewed = await readReviewedPlugins(reviewedBundle);
  if (reviewed.has(overview.id)) throw new Error('A reviewed plug-in uses a reserved identifier');
  const catalog = new Map([[overview.id, overview], ...reviewed]);
  const shutdown = new AbortController();
  let plugins;
  let loadError;
  try {
    plugins = await readState(path);
  } catch {
    plugins = new Map();
    loadError = 'The saved plug-in settings could not be read';
  }
  let dispose;
  let tail = Promise.resolve();

  function startupEnabled(state) {
    const entry = state.get(overview.id);
    return entry?.version === overview.version && entry.enabled;
  }

  function listing() {
    return {
      plugins: [...catalog.values()].map(({ id, version, description, tools, operation, galleryZIP, canvasSnapshot, handdrawInspiration }) => {
        const entry = plugins.get(id);
        return { id, version, description, tools, source: 'app-bundle', installedVersion: entry?.version ?? null,
          enabled: Boolean(entry?.enabled && entry.version === version), upgradeAvailable: Boolean(entry && entry.version !== version),
          ...(operation ? { inspection: operation } : {}), ...(galleryZIP ? { galleryZIPAvailable: true } : {}),
          ...(canvasSnapshot ? { canvasSnapshotAvailable: true } : {}),
          ...(handdrawInspiration ? { inspirationAvailable: true } : {}) };
      }),
      ...(loadError ? { error: loadError } : {}),
    };
  }

  if (startupEnabled(plugins)) dispose = mountOverview(context);
  async function change(action, { id }) {
    if (loadError) throw new Error(loadError);
    const definition = catalog.get(id);
    if (!definition) throw new Error('The plug-in is not in the app bundle');
    const previous = plugins.get(id);
    if (action === 'install' && previous) return listing();
    if (action !== 'install' && !previous) throw new Error('Install this plug-in first');
    if (action === 'enable' && previous.version !== definition.version) throw new Error('Upgrade this plug-in first');
    const next = new Map(plugins);
    switch (action) {
      case 'install': next.set(id, { id, version: definition.version, enabled: false }); break;
      case 'enable': next.set(id, { ...previous, enabled: true }); break;
      case 'disable': next.set(id, { ...previous, enabled: false }); break;
      case 'upgrade': next.set(id, { ...previous, version: definition.version }); break;
      case 'uninstall': next.delete(id); break;
    }
    await saveState(path, next);
    try {
      if (!dispose && startupEnabled(next)) dispose = mountOverview(context);
      if (dispose && !startupEnabled(next)) {
        dispose();
        dispose = undefined;
      }
      plugins = next;
      return listing();
    } catch (error) {
      await saveState(path, plugins);
      throw error;
    }
  }

  async function runReviewed(action, params) {
    shutdown.signal.throwIfAborted();
    if (loadError) throw new Error(loadError);
    const allowed = reviewParameters.get(action);
    if (!params || Object.keys(params).some(key => !allowed.includes(key)) || typeof params.id !== 'string') {
      throw new Error('Choose a reviewed plug-in');
    }
    const definition = reviewed.get(params.id);
    const state = plugins.get(params.id);
    if (!definition || !state?.enabled || state.version !== definition.version) {
      throw new Error('Enable the reviewed app-bundled plug-in first');
    }
    if (action === 'gallery-zip') return exportReviewedGalleryZIP(definition, dataDirectory, params.images, shutdown.signal);
    if (action === 'image-canvas') return inspectReviewedImageCanvas(definition, dataDirectory, params.snapshot, shutdown.signal);
    if (action === 'image-inspiration') return searchReviewedImageInspiration(definition, dataDirectory, params.search, shutdown.signal);
    if (definition.operation === 'session-trash-list' && !listTrash) throw new Error('The host has no session trash service');
    const sessions = definition.operation === 'session-trash-list' ? await listTrash() : [];
    return inspectReviewedPlugin(definition, dataDirectory, sessions, shutdown.signal);
  }

  return {
    dispatch(action, params) {
      if (action === 'catalog') return tail.then(listing);
      const readOnly = reviewParameters.has(action);
      if (!readOnly && !mutations.has(action)) throw new Error('Unknown bundled plug-in action');
      const operation = tail.then(() => readOnly ? runReviewed(action, params) : change(action, params));
      tail = operation.catch(() => {});
      return operation;
    },
    async close() {
      shutdown.abort();
      await tail;
      dispose?.();
    },
  };
}
