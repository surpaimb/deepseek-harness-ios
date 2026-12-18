import { createHash } from 'node:crypto';
import { Readable } from 'node:stream';
import { matchesStillImage } from './reviewed-image-gallery.mjs';
import { reviewedImageRoute } from './reviewed-image-studio.mjs';

const path = '/plugins/dsh-image-gen/canvas-state';
const byteLimit = 2 * 1024 * 1024;
const nodeKinds = new Set(['image', 'draw', 'text', 'note', 'geo', 'arrow', 'frame', 'other']);
const record = value => value && typeof value === 'object' && !Array.isArray(value);
const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');

function invalid() { throw new Error('Invalid reviewed Image Studio canvas snapshot'); }

function checkNode(node) {
  if (!record(node) || !nodeKinds.has(node.kind) || Object.keys(node).some(key => !['kind', 'name', 'text', 'width', 'height'].includes(key))) {
    return invalid();
  }
  // The original route owns field format validation and normalizes dimensions.
  if (Buffer.byteLength(JSON.stringify(node)) > 2048) return invalid();
  return node;
}

function checkImage(value) {
  if (!record(value) || Object.keys(value).length !== 4) return invalid();
  const { mediaType, width, height, base64 } = value;
  if (!Number.isInteger(width) || !Number.isInteger(height) || width < 1 || width > 2048 || height < 1 || height > 2048 ||
      typeof base64 !== 'string' || base64.length > 4 * Math.ceil(byteLimit / 3)) return invalid();
  const data = Buffer.from(base64, 'base64');
  if (data.length > byteLimit || data.toString('base64') !== base64 || !matchesStillImage(data, mediaType, width, height)) return invalid();
  return { data, mediaType, width, height, attachmentId: sha256(data), bytes: data.length };
}

export function checkedCanvasSnapshot(value) {
  if (!record(value) || Object.keys(value).some(key => !['nodes', 'selectedIndices', 'image'].includes(key)) ||
      !Array.isArray(value.nodes) || value.nodes.length > 48 || !Array.isArray(value.selectedIndices) || value.selectedIndices.length > 16 ||
      new Set(value.selectedIndices).size !== value.selectedIndices.length ||
      value.selectedIndices.some(index => !Number.isInteger(index) || index < 0 || index >= value.nodes.length) ||
      (value.image !== undefined && value.selectedIndices.length === 0)) return invalid();
  const nodes = value.nodes.map(checkNode);
  return { nodes, selection: value.selectedIndices.map(index => nodes[index]), image: value.image === undefined ? undefined : checkImage(value.image) };
}

export function imageCanvasServices(context, { nodes, selection, image }) {
  const body = {
    clientInstance: 'ios-embedded-canvas', connected: true, updatedAt: Date.now(), nodeCount: nodes.length, nodes,
    selection: { count: selection.length, kinds: [...new Set(selection.map(node => node.kind))], items: selection },
    ...(image ? { selectionImage: `data:${image.mediaType};base64,${Buffer.from(image.data).toString('base64')}`, selectionStatus: 'ready' } : {}),
  };
  const request = Object.assign(Readable.from([JSON.stringify(body)]), {
    method: 'POST', url: path, headers: Object.freeze({ host: 'embedded.invalid', 'content-type': 'application/json' }),
  });
  const tools = new Map();
  let saved;
  const read = reviewedImageRoute(context, request, {
    imageLimits: { maxImageBytes: byteLimit },
    async saveImage({ data, mediaType }) {
      if (!image || saved || mediaType !== image.mediaType || sha256(data) !== image.attachmentId) return invalid();
      const { attachmentId, bytes, width, height } = image;
      saved = { attachmentId, mediaType, bytes, width, height };
      return saved;
    },
  }, tool => {
    // These are private callbacks from the original package, never tools exposed to a model.
    if (tool.name !== 'canvas_state' && tool.name !== 'view_canvas') return () => {};
    if (tools.has(tool.name) || typeof tool.execute !== 'function') return invalid();
    tools.set(tool.name, tool);
    return () => tools.delete(tool.name);
  });

  return async () => {
    let status, response;
    await read({ writeHead: value => { status = value; }, end: value => { response = value; } });
    if (status !== 200 || typeof response !== 'string' || Buffer.byteLength(response) > 1024 || JSON.parse(response)?.ok !== true) {
      return invalid();
    }
    const state = await tools.get('canvas_state')?.execute({}, {});
    if (state?.connected !== true || state.nodeCount !== nodes.length || state.selectionCount !== selection.length ||
        typeof state.digest !== 'string' || Buffer.byteLength(state.digest) > 16 * 1024 || state.hasSelectionImage !== Boolean(image)) return invalid();
    if (image) {
      const view = await tools.get('view_canvas')?.execute({}, {});
      if (!saved || view?.attachment?.attachmentId !== saved.attachmentId) return invalid();
    }
    return { schemaVersion: 1, digest: state.digest, nodeCount: state.nodeCount, selectionCount: state.selectionCount,
      selectionImage: saved ?? null };
  };
}
