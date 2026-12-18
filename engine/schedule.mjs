import { createHash } from 'node:crypto';
import { join } from 'node:path';
import Storage from '@deepseek-ai/dsh-storage';
import * as StorageDomain from '@deepseek-ai/dsh-storage-domain';
import * as StorageJSON from '@deepseek-ai/dsh-storage-json';
import { validateSessionId } from './persistence.mjs';
import { mobileScheduleModule } from './locked-schedule-runtime.mjs';
import { canonicalDirectory, contains } from './workspace.mjs';

export async function validateScheduleTarget(root, workspace, sessionId) {
  validateSessionId(sessionId);
  const header = (await root.sessionPersistence.stat(sessionId))?.header;
  const directory = header && await canonicalDirectory(header.cwd).catch(() => undefined);
  if (!directory || header.origin === 'subagent' || !contains(workspace, directory)) {
    throw new Error('Select an existing root session in this workspace');
  }
}

function validateInstruction(value) {
  if (value !== undefined && (typeof value !== 'string' || Buffer.byteLength(value) > 32 * 1024)) {
    throw new Error('Schedule instructions must be text up to 32 KiB');
  }
}

export async function mountMobileSchedule(root, dataDirectory, workspace) {
  const workspaceKey = createHash('sha256').update(workspace).digest('hex');
  const { default: ScheduleService, SourceError } = await mobileScheduleModule();
  await root.plugin(Storage);
  await root.plugin(StorageJSON, { root: join(dataDirectory, 'schedules', workspaceKey) });
  await root.plugin(StorageDomain, { backend: 'json' });
  const schedule = await root.plugin(ScheduleService, { deliveryHistoryRecords: 200 });

  async function validateTarget(target) {
    if (target?.kind !== 'session') throw new Error('Choose an existing session for schedule delivery');
    await validateScheduleTarget(root, workspace, target.sessionId);
  }

  return {
    async dispatch(method, params) {
      switch (method) {
        case 'create':
          validateInstruction(params.prompt);
          await validateTarget(params.target);
          return root.schedule.remoteCreate(params);
        case 'list':
          return root.schedule.remoteList(params);
        case 'view':
          return root.schedule.view(params);
        case 'history':
          return root.schedule.remoteHistory(params);
        case 'edit':
          if (params.action === 'update') {
            validateInstruction(params.patch?.prompt);
            if (params.patch?.target !== undefined) await validateTarget(params.patch.target);
          }
          return root.schedule.remoteEdit(params);
        case 'run':
          return root.schedule.run(params);
        case 'submit-observation':
          if (typeof params.id !== 'string' || !params.id.length || typeof params.text !== 'string') {
            throw new Error('A schedule ID and observation text are required');
          }
          try {
            await root.schedule.submit(params.id, { text: params.text });
          } catch (error) {
            if (error instanceof SourceError) return { code: error.code };
            throw error;
          }
          return { submitted: true };
        default:
          throw new Error('Unknown schedule method');
      }
    },
    close() { return schedule.dispose(); },
  };
}
