import { PassThrough, Readable, Writable } from 'node:stream';
import { ndJsonStream } from '@agentclientprotocol/sdk';
import * as Acp from '@deepseek-ai/dsh-acp';

export const acpMcpOnDemandAvailable = Acp.mobileMcpOnDemand === true;

/** Mount the official ACP profile endpoint on streams owned by the app. */
export async function createAcpBridge(root, { provider, model } = {}) {
  const input = new PassThrough();
  const output = new PassThrough();
  const stream = ndJsonStream(Writable.toWeb(output), Readable.toWeb(input));

  function disconnect() {
    input.destroy();
    output.destroy();
  }

  let scope;
  try {
    scope = await root.plugin(Acp, { provider, model, stream });
  } catch (error) {
    disconnect();
    throw error;
  }

  let closing;
  return {
    input,
    output,
    close() {
      // Release pending client permission requests before disposing their agents.
      closing ??= (async () => {
        disconnect();
        await scope.dispose();
      })();
      return closing;
    },
  };
}
