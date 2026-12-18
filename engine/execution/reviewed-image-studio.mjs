const path = '/plugins/dsh-image-gen/studio';
const status = new Set(['supported', 'unavailable', 'unknown']);

function invalid() { throw new Error('The reviewed image plug-in returned invalid capabilities'); }

function text(value) {
  if (typeof value !== 'string' || !value.trim() || Buffer.byteLength(value) > 300 || /[\u0000-\u001f\u007f]/.test(value)) return invalid();
  return value;
}

function optionalText(value) {
  return value === undefined || value === '' ? null : text(value);
}

function options(values) {
  if (!Array.isArray(values) || values.length > 48) return invalid();
  return values.map(row => ({ value: text(row?.value), label: text(row?.label) }));
}

function resolutions(value) {
  if (value === undefined) return {};
  if (!value || typeof value !== 'object' || Array.isArray(value) || Object.keys(value).length > 40) return invalid();
  return Object.fromEntries(Object.entries(value).map(([ratio, rows]) => [text(ratio), options(rows)]));
}

function watermark(value) {
  if (value === undefined) return null;
  const generate = value?.generate?.status;
  const edit = value?.edit?.status;
  if (!status.has(generate) || !status.has(edit)) return invalid();
  return { generate, edit };
}

function project({ providers, activeProvider, workspaces, modelDiscoveryPending }) {
  if (!Array.isArray(providers) || providers.length === 0 || providers.length > 24 ||
      workspaces?.length !== 0 || modelDiscoveryPending) return invalid();
  const rows = providers.map(row => {
    if (row?.configured !== false || typeof row.supportsEditing !== 'boolean') return invalid();
    return {
      provider: text(row.provider), label: text(row.label), model: optionalText(row.model),
      supportsEditing: row.supportsEditing,
      modelOptions: options(row.modelOptions ?? []), ratioOptions: options(row.ratioOptions),
      qualityOptions: options(row.qualityOptions), defaultRatio: text(row.defaultRatio), defaultQuality: text(row.defaultQuality),
      resolutionOptions: resolutions(row.resolutionOptions), defaultResolution: optionalText(row.defaultResolution),
      generationQualityOptions: options(row.generationQualityOptions ?? []),
      defaultGenerationQuality: optionalText(row.defaultGenerationQuality), watermark: watermark(row.watermarkCapabilities),
    };
  });
  const ids = new Set(rows.map(row => row.provider));
  if (ids.size !== rows.length || !ids.has(activeProvider)) return invalid();
  return { schemaVersion: 1, defaultProvider: activeProvider, providers: rows };
}

export function reviewedImageServices(context, attachments, register = () => () => {}) {
  context.provide('tools', { register });
  context.provide('attachments', attachments);
  context.provide('credentials', { resolve: async () => undefined });
}

export function reviewedImageRoute(context, request, attachments, register) {
  let handle;
  reviewedImageServices(context, attachments, register);
  context.provide('connection', { requestRejection: incoming => incoming === request ? undefined : 403 });
  context.provide('webServer', {
    register(route) {
      // Keep one original handler for this synthetic request; there is no HTTP listener.
      if (route.kind !== 'exact' || route.path !== request.url) return () => {};
      if (handle || typeof route.handler !== 'function') throw new Error('Duplicate reviewed image plug-in route');
      handle = route.handler;
      return () => { handle = undefined; };
    },
  });
  return response => {
    if (typeof handle !== 'function') throw new Error('The reviewed image plug-in did not register its approved route');
    return handle(request, response);
  };
}

export function imageStudioServices(context) {
  const request = Object.freeze({ method: 'GET', url: path, headers: Object.freeze({ host: 'embedded.invalid' }) });
  const read = reviewedImageRoute(context, request, { imageLimits: { maxImageBytes: 1 } });
  return async () => {
    let code, payload;
    await read({
      writeHead: value => { code = value; },
      end: value => { payload = value; },
    });
    if (code !== 200 || typeof payload !== 'string' || Buffer.byteLength(payload) > 256 * 1024) return invalid();
    return project(JSON.parse(payload));
  };
}
