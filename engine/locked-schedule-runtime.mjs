import { createHash } from 'node:crypto';
import { registerHooks } from 'node:module';

// @deepseek-ai/dsh-schedule 0.3.0-rc.2, npm lib/index.js. The package has no
// timer-delivery hook. Keep this adapter limited to the locked JS artifact and
// leave the installed dependencies and the standalone official CLI untouched.
const upstreamDigest = '0f088872a0f7295565b90c6eb7e93f6c5afd810b2904b41df795cecc0403c52f';

function replace(source, before, after) {
  if (source.indexOf(before) === -1 || source.indexOf(before) !== source.lastIndexOf(before)) {
    throw new Error('The locked DSH schedule adapter no longer matches its package');
  }
  return source.replace(before, () => after);
}

function addMobileDelivery(source) {
  if (createHash('sha256').update(source).digest('hex') !== upstreamDigest) {
    throw new Error('The mobile schedule recovery adapter requires @deepseek-ai/dsh-schedule 0.3.0-rc.2');
  }
  const implementation = JSON.stringify(new URL('./schedule-delivery.mjs', import.meta.url).href);
  source = `import { MobileScheduleDelivery } from ${implementation};\n${source}`;
  source = replace(source,
    'constructor(ctx, tasks, transact, commit, changed, limits, resolveAgent, sessionController) {',
    'constructor(ctx, tasks, transact, commit, changed, limits, resolveAgent, sessionController, intents) {\n'
      + '\t\tthis.mobileDelivery = new MobileScheduleDelivery(intents);');
  source = replace(source,
    '}, () => this.borrowSessionController())).requestDrive();',
    '}, () => this.borrowSessionController(), intentDomain.table("intents"))).requestDrive();');
  source = replace(source,
    'tables: { tasks: domainTable(scheduleTaskSchema) }\n});',
    `tables: { tasks: domainTable(scheduleTaskSchema) }
});
const mobileScheduleIntents = defineDomain({
  name: "schedule_intents",
  version: 1,
  tables: { intents: domainTable(z$1.object({
    targetSessionId: sessionIdSchema,
    text: z$1.string(),
    members: z$1.array(z$1.object({
      taskId: z$1.string().min(1),
      timingIdentity: z$1.string().regex(/^[a-f0-9]{64}$/),
      prompt: z$1.string().optional(),
      updatedAt: instantSchema.optional(),
      occurrence: z$1.object({ occurrenceAt: instantSchema, nextScheduledAt: instantSchema.optional() }).strict()
    }).strict()).min(1)
  }).strict()) }
});`);
  const closeDomains = 'Promise.all([domain.close(), intentDomain?.close()])';
  source = replace(source,
    'const domain = await this.ready;\n\t\t\t\tconst cleanup = async () => {',
    'const domain = await this.ready;\n\t\t\t\tlet intentDomain;\n\t\t\t\tconst cleanup = async () => {');
  source = replace(source,
    'await domain.close();\n\t\t\t\t\t} catch (error) {',
    `await ${closeDomains};\n\t\t\t\t\t} catch (error) {`);
  source = replace(source,
    'try {\n\t\t\t\t\tctx.effect(function* () {',
    'try {\n\t\t\t\t\tintentDomain = await ctx.storageDomain.open(mobileScheduleIntents);\n\t\t\t\t\tctx.effect(function* () {');
  source = replace(source,
    'await rethrowAfterCleanup(error, () => domain.close());',
    `await rethrowAfterCleanup(error, () => ${closeDomains});`);
  source = replace(source,
    'async drive() {\n\t\tthis.time.arm(void 0);',
    'async drive() {\n\t\tthis.time.arm(void 0);\n\t\tawait this.mobileDelivery.recover(this);');
  source = replace(source,
    'const due = this.tasks().filter((task) => task.status === "active" && !this.executing.has(task.record.id)',
    'const due = this.tasks().filter((task) => task.status === "active" && !this.mobileDelivery.hasPending(task) && !this.executing.has(task.record.id)');
  source = replace(source,
    'const next = this.tasks().filter((task) => task.status === "active" && !failed.has(task.record.id)',
    'const next = this.tasks().filter((task) => task.status === "active" && !this.mobileDelivery.hasPending(task) && !failed.has(task.record.id)');
  source = replace(source,
    'this.time.arm(next);',
    'const retry = this.mobileDelivery.retryAt(this);\n\t\tthis.time.arm(next === void 0 ? retry : Math.min(next, retry ?? next));');
  source = replace(source,
    'if (this.executing.has(id) || this.nextAdmissionAt(task) > Date.now()',
    'if (this.mobileDelivery.hasPending(task) || this.executing.has(id) || this.nextAdmissionAt(task) > Date.now()');
  source = replace(source,
    'async send(agent, text, held) {\n\t\tconst message = createUserMessage({',
    'async send(agent, text, held, preparedMessage) {\n\t\tconst message = preparedMessage ?? createUserMessage({');

  const start = source.indexOf('\t\t\tconst held = deliveries.filter');
  const end = source.indexOf('\t\t\treturn [];\n\t\t} catch (error) {', start);
  if (start === -1 || end === -1) throw new Error('Could not locate timed delivery in the locked schedule package');
  return source.slice(0, start)
    + '\t\t\tawait this.mobileDelivery.deliver(this, target, deliveries, text, committed);\n'
    + source.slice(end);
}

let scheduleModule;

export function mobileScheduleModule() {
  return scheduleModule ??= loadScheduleModule();
}

async function loadScheduleModule() {
  // Use a distinct URL so an unmodified import elsewhere in the process is unaffected.
  const url = new URL(import.meta.resolve('@deepseek-ai/dsh-schedule'));
  url.searchParams.set('dsh-ios-delivery-recovery', '1');
  const hooks = registerHooks({
    load(id, context, nextLoad) {
      const loaded = nextLoad(id, context);
      if (id !== url.href) return loaded;
      return { ...loaded, source: addMobileDelivery(Buffer.from(loaded.source).toString('utf8')) };
    },
  });
  try {
    return await import(url.href);
  } finally {
    hooks.deregister();
  }
}
