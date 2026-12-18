import * as DeepSeekProvider from '@deepseek-ai/dsh-llm-deepseek-api-key';

const routes = new Map([
  ['openai-compatible', {
    api: 'openai-completions', baseURL: 'https://api.openai.com/v1',
  }],
  ['anthropic-compatible', {
    api: 'anthropic-messages', baseURL: 'https://api.anthropic.com',
  }],
  ['gemini-compatible', {
    api: 'google-generative-ai', baseURL: 'https://generativelanguage.googleapis.com/v1beta',
  }],
  ['ethergate', { api: 'openai-completions', baseURL: 'https://ethergate.cn/v1' }],
]);

export async function mountProvider(context, { provider, model, baseURL, credentialRef, inputModalities }) {
  if (inputModalities !== undefined && (!Array.isArray(inputModalities) ||
      !inputModalities.includes('text') || new Set(inputModalities).size !== inputModalities.length ||
      inputModalities.some(value => value !== 'text' && value !== 'image'))) {
    throw new Error('Model input modalities must include text and may include image');
  }
  if (provider === 'deepseek-official') {
    return context.plugin(DeepSeekProvider, {
      apiKeyEnv: credentialRef,
      ...(baseURL ? { baseURL } : {}),
    });
  }
  const route = routes.get(provider);
  if (!route) throw new Error('Unsupported provider route');
  if (provider === 'ethergate' && baseURL !== undefined &&
      baseURL.replace(/\/$/, '') !== route.baseURL) {
    throw new Error('An EtherGate credential requires the official EtherGate endpoint');
  }
  const endpoint = baseURL ?? route.baseURL;
  const plugin = await import('@deepseek-ai/dsh-llm-pi-ai');
  return context.plugin(plugin, {
    providers: {
      [provider]: {
        api: route.api,
        baseURL: endpoint,
        apiKeyEnv: credentialRef,
        models: [{ id: model, ...(inputModalities ? { input: inputModalities } : {}) }],
      },
    },
  });
}
