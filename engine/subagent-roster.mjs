import { ROOT_AGENT_NAME } from '@deepseek-ai/dsh-subagent';
import { defineTool, ToolContextUnavailableError } from '@deepseek-ai/dsh-tools';

export function installSubagentRoster(context) {
  const activity = sessionId => context.agents.get(sessionId)?.status === 'running' ? 'running' : 'inactive';
  context.tools.register(defineTool({
    name: 'list_agents',
    host: 'independent',
    description: 'List the current subagent tree, including its root, continuable children, and shared execution capacity. '
      + 'A running agent has an active turn. An inactive agent may be idle, finished, or unloaded.',
    parameters: {},
    isConcurrencySafe: () => true,
    output: {
      schema: {
        type: 'object',
        additionalProperties: false,
        properties: {
          running: { type: 'integer', required: true },
          limit: { type: 'integer', required: true },
          agents: {
            type: 'array',
            required: true,
            items: {
              type: 'object',
              additionalProperties: false,
              properties: {
                name: { type: 'string', required: true },
                status: {
                  type: 'string', required: true,
                  enum: ['running', 'inactive', 'corrupt', 'unsupported', 'unavailable'],
                },
                description: { type: 'string' },
              },
            },
          },
        },
      },
      render(_args, { running, limit, agents }) {
        const lines = agents.map(({ name, status, description }) =>
          description === undefined ? `${name} [${status}]` : `${name} [${status}] — ${description}`);
        const text = [`Subagent capacity: running=${running}, limit=${limit}`, ...lines].join('\n');
        return [{ type: 'text', text }];
      },
    },
    async execute(_args, { agent, signal }) {
      if (!agent) throw new ToolContextUnavailableError('list_agents requires a calling agent');
      const root = context.subagents.rootOf(agent);
      const descendants = await context.subagents.listDescendants(root.id, signal);
      const agents = [{ name: ROOT_AGENT_NAME, status: activity(root.id), description: 'root agent' }];
      for (const entry of descendants) {
        const name = entry.path ?? entry.id;
        if (entry.kind === 'diagnostic') {
          agents.push({ name, status: entry.reason });
        } else if (entry.mode === 'continuable') {
          agents.push({ name, status: activity(entry.id), description: entry.label });
        }
      }
      return { ...context.subagents.capacityOf(agent), agents };
    },
  }));
}
