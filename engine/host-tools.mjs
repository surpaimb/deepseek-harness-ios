import { assertObjectJsonSchema, validateJsonSchemaValue, isPlainJsonRecord } from '@deepseek-ai/dsh-tools';

export function validateHostTools(tools = []) {
  if (!Array.isArray(tools) || tools.length > 32) throw new Error('Provide at most 32 host tool definitions');
  const names = new Set();
  return tools.map(tool => {
    if (!isPlainJsonRecord(tool) || typeof tool.name !== 'string' || !/^host_[a-z][a-z0-9_]{0,57}$/.test(tool.name)) {
      throw new Error('Host tool names must begin with host_ and use lowercase letters, digits, or underscores');
    }
    const { name, description, parameters } = tool;
    if (names.has(name)) throw new Error(`Duplicate host tool: ${name}`);
    if (typeof description !== 'string' || description.trim().length === 0 || description.length > 512) {
      throw new Error(`Invalid description for host tool: ${name}`);
    }
    const schemaBytes = Buffer.byteLength(JSON.stringify(parameters) ?? '');
    if (schemaBytes > 16 * 1024) throw new Error(`Schema is too large for host tool: ${name}`);
    assertObjectJsonSchema(parameters);
    names.add(name);
    return { name, description, parameters };
  });
}

export function registerHostTool(context, transport, definition, registration) {
  const { name, parameters } = definition;
  return context.tools.register({
    ...definition,
    output: { schema: { type: 'string' }, render: (_arguments, text) => [{ type: 'text', text }] },
    async execute(input, execution) {
      const { agent, callId, signal } = execution;
      if (validateJsonSchemaValue(parameters, input).length) throw new Error('Arguments do not match the host tool schema');
      await context.sessionPersistence.checkpoint(agent.session.id);
      if (registration && !registration.isCurrent(execution)) throw new Error('The host tool registration has changed');
      const result = await transport.request('tool/execute', {
        sessionId: agent.session.id, toolName: name, callId, input,
        ...(registration ? { revision: registration.revision } : {}),
      }, signal);
      if (!isPlainJsonRecord(result) || typeof result.text !== 'string' ||
          (result.isError !== undefined && typeof result.isError !== 'boolean') ||
          Buffer.byteLength(result.text) > 128 * 1024) {
        throw new Error('Invalid host tool reply');
      }
      if (result.isError) throw new Error(result.text);
      return result.text;
    },
  });
}
