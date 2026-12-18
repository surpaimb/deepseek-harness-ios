import { createUserMessage } from '@deepseek-ai/dsh-llm';

const maximumInput = 128 * 1024;

function textContent(text) {
  if (typeof text !== 'string' || !text.trim() || Buffer.byteLength(text) > maximumInput) {
    throw new Error('Provide non-blank input up to 128 KiB');
  }
  return [{ type: 'text', text }];
}

function item(message) {
  return {
    id: message.id,
    text: message.content.filter(block => block.type === 'text').map(block => block.text).join(''),
    imageCount: message.content.filter(block => block.type === 'image').length,
    editable: message.content.length === 1 && message.content[0].type === 'text',
  };
}

export const liveInputMethods = new Set(['session/input/list', 'session/input/steer', 'session/input/update']);

export function handleLiveInput(agent, method, params) {
  const { inbox } = agent;
  if (method === 'session/input/list') {
    return { nextStep: inbox.nextStep.map(item), nextTurn: inbox.nextTurn.map(item) };
  }
  if (method === 'session/input/steer') {
    const message = createUserMessage({ source: { kind: 'user' }, content: textContent(params.text) });
    agent.steer(message);
    return { messageId: message.id };
  }

  const message = inbox.nextTurn.find(entry => entry.id === params.messageId);
  if (!message) throw new Error('The message is no longer queued for a later turn');
  switch (params.action) {
    case 'edit':
      if (!item(message).editable) throw new Error('Only a text-only message can be edited');
      inbox.replace(message.id, { ...message, content: textContent(params.text) });
      break;
    case 'remove':
      inbox.remove(message.id);
      break;
    case 'steer':
      if (agent.status !== 'running') throw new Error('Steering a queued message requires an active turn');
      inbox.remove(message.id);
      agent.steer(message);
      break;
    default:
      throw new Error('Unknown queued input action');
  }
  return {};
}
