import { createHash, randomBytes, randomUUID } from 'node:crypto';
import { lstat, readFile, rename, rm, writeFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { isSkillName } from '@deepseek-ai/dsh-skill';
import { parseDocument } from 'yaml';
import { contains, validateWorkspacePath } from './workspace.mjs';

export const skillResourceToolName = 'skill_resource';
const providerName = 'ios-installed-skills';
const maximumStateBytes = 8 * 1024 * 1024;
const maximumPackageBytes = 512 * 1024;
const maximumTextBytes = 64 * 1024;
const textExtensions = /\.(?:md|txt|json|ya?ml|csv|xml)$/;

function isRecord(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function assertFields(object, fields, message) {
  if (!isRecord(object) || Object.keys(object).some(key => !fields.includes(key))) throw new Error(message);
}

function requireName(name) {
  if (typeof name !== 'string' || name.length > 64 || !isSkillName(name)) {
    throw new Error('Use a lowercase kebab-case skill or package name of at most 64 characters');
  }
  return name;
}

function requireText(value, bytes, message) {
  if (typeof value !== 'string' || Buffer.byteLength(value) > bytes || value.includes('\0')) throw new Error(message);
  return value;
}

function relativePath(path) {
  const pathMessage = 'Use a bounded relative path with no dot or parent components';
  try {
    validateWorkspacePath(path);
  } catch {
    throw new Error(pathMessage);
  }
  if (path.length > 256 || path.split('/').some(part => !part || part === '.')) {
    throw new Error(pathMessage);
  }
  return path;
}

function resourcePath(path) {
  if (!textExtensions.test(relativePath(path)) || !path.split('/').every(part => /^[\p{L}\p{N}_-][\p{L}\p{N}\p{M}_. -]*$/u.test(part))) {
    throw new Error('Skill resources must be text, Markdown, JSON, YAML, CSV or XML');
  }
  return path;
}

function placement(input = { kind: 'user' }) {
  assertFields(input, ['kind', 'projectPath'], 'Invalid skill package placement');
  if (input.kind === 'user' && input.projectPath === undefined) return { kind: 'user' };
  if (input.kind === 'project') {
    const projectPath = input.projectPath ?? '';
    return { kind: 'project', projectPath: projectPath === '' ? '' : relativePath(projectPath) };
  }
  throw new Error('Choose a user scope or a project directory in the workspace');
}

function fieldText(value, limit, message) {
  const text = requireText(value, limit, message).trim();
  if (!text) throw new Error(message);
  return text;
}

function invocationFlag(metadata, key, fallback) {
  if (!Object.hasOwn(metadata, key)) return fallback;
  const value = metadata[key];
  const token = typeof value === 'string' ? value.toLowerCase() : value;
  if ([true, 1, 'true', 'yes', 'on', '1'].includes(token)) return true;
  if ([false, 0, 'false', 'no', 'off', '0'].includes(token)) return false;
  throw new Error(`The ${key} skill field must be a boolean`);
}

function parseSkill(document) {
  assertFields(document, ['markdown', 'resources'], 'Use only SKILL.md text and declared reference files');
  const markdown = requireText(document.markdown, maximumTextBytes, 'SKILL.md must be at most 64 KiB of text');
  const lines = markdown.replace(/^\uFEFF/u, '').split(/\r?\n/);
  const end = lines.indexOf('---', 1);
  if (lines[0] !== '---' || end < 2) throw new Error('SKILL.md requires YAML frontmatter');
  const yaml = requireText(lines.slice(1, end).join('\n'), 8192, 'SKILL.md frontmatter exceeds 8 KiB');
  let fields;
  try {
    const parsed = parseDocument(yaml, { uniqueKeys: true, strict: true });
    if (parsed.errors.length || parsed.warnings.length) throw new Error('Invalid YAML');
    fields = parsed.toJS({ maxAliasCount: 0 });
  } catch {
    throw new Error('Invalid SKILL.md YAML frontmatter');
  }
  if (!isRecord(fields)) throw new Error('SKILL.md frontmatter must be a mapping');
  const name = requireName(fields.name);
  const description = fieldText(fields.description, 2048, 'SKILL.md requires a description of at most 2 KiB');
  const whenToUse = fields.whenToUse === undefined ? undefined
    : fieldText(fields.whenToUse, 2048, 'Invalid SKILL.md whenToUse');
  if (['disableModelInvocation', 'userInvocable', 'modelInvocable'].some(key => Object.hasOwn(fields, key))) {
    throw new Error('Use disable-model-invocation and user-invocable in SKILL.md');
  }
  const invocation = {
    modelInvocable: !invocationFlag(fields, 'disable-model-invocation', false),
    userInvocable: invocationFlag(fields, 'user-invocable', true),
  };
  const content = lines.slice(end + 1).join('\n').trim();
  if (!content) throw new Error('SKILL.md requires an instruction body');

  const references = document.resources ?? [];
  if (!Array.isArray(references) || references.length > 32) throw new Error('Use at most 32 resource files per skill');
  const resources = new Map();
  for (const reference of references) {
    assertFields(reference, ['path', 'text'], 'Invalid skill resource');
    const path = resourcePath(reference.path);
    if (resources.has(path)) throw new Error('Duplicate skill resource path');
    resources.set(path, requireText(reference.text, maximumTextBytes, 'A skill reference exceeds 64 KiB of text'));
  }
  const metadata = isRecord(fields.metadata) ? fields.metadata : undefined;
  return { name, description, whenToUse, invocation, content, metadata, resources,
    document: { markdown, resources: [...resources].map(([path, text]) => ({ path, text })) } };
}

function compilePackage(value) {
  assertFields(value, ['formatVersion', 'id', 'version', 'skills', 'dependencies'], 'Skill packages contain a version, identifier and instruction documents');
  if (value.formatVersion !== 1 || !Number.isSafeInteger(value.version) || value.version < 1 ||
      !Array.isArray(value.skills) || value.skills.length < 1 || value.skills.length > 16) {
    throw new Error('Use a version 1 package format with 1 to 16 skill documents and a positive revision');
  }
  const id = requireName(value.id);
  if (Buffer.byteLength(JSON.stringify(value)) > maximumPackageBytes) throw new Error('A skill package exceeds 512 KiB');
  const skills = value.skills.map(parseSkill);
  if (new Set(skills.map(skill => skill.name)).size !== skills.length) throw new Error('Duplicate skill name in this package');
  const dependencies = value.dependencies ?? [];
  if (!Array.isArray(dependencies) || dependencies.length > 8) throw new Error('Use at most eight pinned skill dependencies');
  const pinned = new Map();
  for (const dependency of dependencies) {
    assertFields(dependency, ['id', 'version'], 'Invalid skill dependency');
    const name = requireName(dependency.id);
    if (name === id || pinned.has(name) || !Number.isSafeInteger(dependency.version) || dependency.version < 1) {
      throw new Error('Each skill dependency needs a different name and an exact revision');
    }
    pinned.set(name, { id: name, version: dependency.version });
  }
  return { document: { formatVersion: 1, id, version: value.version, skills: skills.map(skill => skill.document),
    ...(pinned.size ? { dependencies: [...pinned.values()] } : {}) }, skills };
}

function key(scope, id, workspaceID) {
  return JSON.stringify([scope.kind, workspaceID, scope.projectPath, id]);
}

function installedPackage(compiled, placement, enabled, workspaceID, registry = compiled.registry) {
  const reference = randomBytes(32).toString('hex');
  return { ...compiled, placement, enabled, workspaceID, registry, reference };
}

function validSource(value) {
  return typeof value === 'string' && /^[a-f0-9]{64}$/.test(value);
}

function checkDependencies(records) {
  const verified = new Set();
  const visiting = new Set();
  function visit(id) {
    if (visiting.has(id)) throw new Error('Circular skill package dependency');
    if (verified.has(id)) return;
    const record = records.get(id);
    visiting.add(id);
    for (const dependency of record.document.dependencies ?? []) {
      const dependencyKey = key(record.placement, dependency.id, record.workspaceID);
      const child = records.get(dependencyKey);
      if (child?.document.version !== dependency.version ||
          (record.registry && child.registry?.source !== record.registry.source)) {
        throw new Error(`${record.document.id} requires ${dependency.id} at revision ${dependency.version} in the same placement and catalog`);
      }
      visit(dependencyKey);
    }
    visiting.delete(id);
    verified.add(id);
  }
  for (const id of records.keys()) visit(id);
}

function publicSkill(skill) {
  const { name, description, whenToUse, invocation, metadata, resources } = skill;
  return { name, description, whenToUse, invocation, metadata, resourcePaths: [...resources.keys()].sort() };
}

function assertUniqueSkills(records, candidate) {
  const { placement, workspaceID } = candidate;
  const currentKey = key(placement, candidate.document.id, workspaceID);
  const names = new Set(candidate.skills.map(skill => skill.name));
  for (const [otherKey, other] of records) {
    if (otherKey === currentKey || key(other.placement, '', other.workspaceID) !== key(placement, '', workspaceID)) continue;
    if (other.skills.some(skill => names.has(skill.name))) throw new Error('Another package already owns this skill name in the selected scope');
  }
}

function scaffold(params) {
  const name = requireName(params.name);
  const description = fieldText(params.description, 2048, 'Provide a description of at most 2 KiB');
  const markdown = `---\nname: ${name}\ndescription: ${JSON.stringify(description)}\n---\n\n# ${name}\n\nDescribe the task and the steps the agent should follow.\n`;
  return { formatVersion: 1, id: name, version: 1, skills: [{ markdown, resources: [] }] };
}

async function readState(path) {
  try {
    const entry = await lstat(path);
    if (!entry.isFile() || entry.nlink !== 1 || entry.size > maximumStateBytes) throw new Error('Invalid skill package storage');
  } catch (error) {
    if (error.code === 'ENOENT') return new Map();
    throw error;
  }
  const decoded = JSON.parse(await readFile(path, 'utf8'));
  if (decoded?.formatVersion !== 1 || !Array.isArray(decoded.packages) || decoded.packages.length > 128) {
    throw new Error('Invalid skill package storage');
  }
  const records = new Map();
  for (const item of decoded.packages) {
    if (typeof item?.enabled !== 'boolean') throw new Error('Invalid skill package state');
    const scope = placement(item.placement);
    const validWorkspace = typeof item.workspaceID === 'string' && /^[a-f0-9]{64}$/.test(item.workspaceID);
    if (scope.kind === 'project' ? !validWorkspace : item.workspaceID !== undefined) {
      throw new Error('Invalid skill package workspace');
    }
    if (item.registry !== undefined) {
      assertFields(item.registry, ['source', 'digest'], 'Invalid saved catalog pin');
      if (!validSource(item.registry.source) || !validSource(item.registry.digest)) throw new Error('Invalid saved catalog pin');
    }
    const record = installedPackage(compilePackage(item.document), scope, item.enabled, item.workspaceID, item.registry);
    const id = key(scope, record.document.id, item.workspaceID);
    if (records.has(id)) throw new Error('Duplicate installed skill package');
    assertUniqueSkills(records, record);
    records.set(id, record);
  }
  checkDependencies(records);
  return records;
}

async function publish(path, records) {
  if (records.size > 128) throw new Error('This scope allows at most 128 skill packages');
  const packages = [...records.values()].map(({ document, placement, enabled, workspaceID, registry }) =>
    ({ document, placement, enabled, workspaceID, registry }));
  const contents = JSON.stringify({ formatVersion: 1, packages });
  if (Buffer.byteLength(contents) > maximumStateBytes) throw new Error('Installed skill packages exceed 8 MiB');
  const temporary = `${path}.${randomUUID()}.tmp`;
  try {
    await writeFile(temporary, contents, { mode: 0o600, flag: 'wx' });
    await rename(temporary, path);
  } finally {
    await rm(temporary, { force: true });
  }
}

export async function openSkillPackages(context, dataDirectory, workspace) {
  const path = join(dataDirectory, 'skill-packages.json');
  let records;
  let error;
  try {
    records = await readState(path);
  } catch {
    records = new Map();
    error = 'The saved skill packages could not be read';
  }
  let invalidate;
  let tail = Promise.resolve();
  let closing = false;

  function activeWorkspaceID() {
    const path = workspace();
    return path && createHash('sha256').update(path).digest('hex');
  }

  function inCurrentWorkspace(record, workspaceID) {
    return record.placement.kind === 'user' || record.workspaceID === workspaceID;
  }

  function candidates(cwd) {
    const result = [];
    const workspaceID = activeWorkspaceID();
    const active = [...records].filter(([, record]) => record.enabled && inCurrentWorkspace(record, workspaceID)).sort(([, a], [, b]) =>
      a.placement.kind.localeCompare(b.placement.kind) ||
      (b.placement.projectPath ?? '').length - (a.placement.projectPath ?? '').length);
    for (const [id, record] of active) {
      const project = record.placement.kind === 'project';
      if (project && (!cwd || !workspace() || !contains(resolve(workspace(), record.placement.projectPath), cwd))) continue;
      for (const skill of record.skills) {
        const { name, description, whenToUse, invocation, metadata } = skill;
        result.push({ name, description, whenToUse, invocation, metadata, provider: providerName,
          rank: project ? 100 : 400, source: project ? 'project-dsh' : 'user-dsh', locator: { id, reference: record.reference } });
      }
    }
    return result;
  }

  function lookup(candidate, cwd) {
    const record = records.get(candidate.locator.id);
    if (!record?.enabled || record.reference !== candidate.locator.reference || !inCurrentWorkspace(record, activeWorkspaceID())) return undefined;
    if (record.placement.kind === 'project' && (!cwd || !workspace() ||
        !contains(resolve(workspace(), record.placement.projectPath), cwd))) return undefined;
    return record.skills.find(skill => skill.name === candidate.name);
  }

  const unregister = context.skills.registerProvider(control => {
    invalidate = control.invalidate;
    return {
      name: providerName,
      async list({ cwd, signal }) { signal?.throwIfAborted(); return candidates(cwd); },
      async get(candidate, { cwd, signal }) {
        signal?.throwIfAborted();
        const skill = lookup(candidate, cwd);
        if (!skill) return undefined;
        const { name, description, whenToUse, invocation, metadata, content, resources } = skill;
        const resourceBase = resources.size ? { kind: 'opaque', description:
          `Call skill_resource with name ${name}, packageRef ${candidate.locator.reference}, and one of these text paths: ${[...resources.keys()].sort().join(', ')}.` } : undefined;
        return { name, description, whenToUse, invocation, metadata, content, provider: providerName, source: candidate.source, resourceBase };
      },
    };
  });

  const removeTool = context.tools.register({
    name: skillResourceToolName,
    description: 'Read one declared text reference from an enabled, model-invocable installed skill.',
    parameters: { type: 'object', properties: { name: { type: 'string' }, path: { type: 'string' }, packageRef: { type: 'string' } },
      required: ['name', 'path', 'packageRef'], additionalProperties: false },
    output: { schema: { type: 'string' }, render: (_args, text) => [{ type: 'text', text }] },
    async execute(args, { agent, signal }) {
      const name = requireName(args.name);
      const path = resourcePath(args.path);
      const cwd = await context.workingDirectory.ensure(agent, signal);
      const summary = (await context.skills.list({ scope: agent, cwd, signal })).find(skill => skill.name === name);
      const candidate = candidates(cwd).find(skill => skill.name === name);
      const skill = candidate && lookup(candidate, cwd);
      if (closing || summary?.provider !== providerName || !summary.invocation.modelInvocable ||
          !skill?.invocation.modelInvocable || args.packageRef !== candidate.locator.reference) {
        throw new Error('This installed skill is not available for model invocation');
      }
      const text = skill.resources.get(path);
      if (text === undefined) throw new Error('This reference is not declared by the installed skill');
      return text;
    },
  });

  function listing() {
    const workspaceID = activeWorkspaceID();
    const current = [...records.values()].filter(record => inCurrentWorkspace(record, workspaceID));
    return { packages: current.map(({ document, placement, enabled, skills, registry }) => ({
      id: document.id, version: document.version, placement, enabled, skills: skills.map(publicSkill),
      ...(registry ? { catalogSource: registry.source, catalogDigest: registry.digest } : {}),
      ...(document.dependencies ? { dependencies: document.dependencies } : {}),
    })), ...(error ? { error } : {}) };
  }

  async function checkPlacement(scope) {
    if (scope.kind !== 'project') return;
    const target = await context.fs.resolve(scope.projectPath || '.', { cwd: workspace() });
    if ((await context.fs.stat(target))?.type !== 'directory') throw new Error('Select an existing project directory');
  }

  async function commit(next) {
    checkDependencies(next);
    await publish(path, next);
    records = next;
    invalidate();
    return listing();
  }

  async function apply(params, scope, workspaceID) {
    assertFields(params, ['packages', 'catalogSource', 'placement'], 'Invalid skill package transaction');
    const { packages, catalogSource } = params;
    if (!validSource(catalogSource) || !Array.isArray(packages) || !packages.length || packages.length > 8) {
      throw new Error('Use one catalog source and at most eight skill releases per transaction');
    }
    await checkPlacement(scope);
    const next = new Map(records);
    const changed = new Set();
    for (const release of packages) {
      assertFields(release, ['package', 'previousVersion', 'digest'], 'Invalid planned skill package release');
      if (!validSource(release.digest)) throw new Error('Invalid skill release digest');
      const compiled = compilePackage(release.package);
      const id = key(scope, compiled.document.id, workspaceID);
      if (changed.has(id)) throw new Error('Duplicate skill release in the transaction');
      changed.add(id);
      const previous = records.get(id);
      if ((previous?.document.version ?? null) !== release.previousVersion ||
          (previous && previous.registry?.source !== catalogSource)) {
        throw new Error('The installed releases changed since the catalog preview');
      }
      if (previous && previous.document.version >= compiled.document.version) {
        throw new Error('An upgrade must increase the package revision');
      }
      next.set(id, installedPackage(compiled, scope, previous?.enabled ?? false, workspaceID,
        { source: catalogSource, digest: release.digest }));
    }
    for (const id of changed) assertUniqueSkills(next, next.get(id));
    return commit(next);
  }

  async function change(action, params) {
    if (error) throw new Error(error);
    const scope = placement(params.placement);
    const workspaceID = scope.kind === 'project' ? activeWorkspaceID() : undefined;
    if (action === 'apply') return apply(params, scope, workspaceID);
    let compiled;
    if (action === 'install-markdown') {
      const document = { markdown: params.markdown, resources: params.resources };
      compiled = compilePackage({ formatVersion: 1, id: parseSkill(document).name, version: 1, skills: [document] });
    } else if (action === 'install' || action === 'upgrade') {
      compiled = compilePackage(params.package);
    }
    const id = key(scope, compiled?.document.id ?? requireName(params.id), workspaceID);
    const previous = records.get(id);
    if (action === 'export') {
      if (!previous) throw new Error('The skill package is not installed');
      return { package: previous.document };
    }
    if (action.startsWith('install') ? previous : !previous) {
      throw new Error(previous ? 'The skill package is already installed' : 'The skill package is not installed');
    }
    const next = new Map(records);
    if (compiled) {
      await checkPlacement(scope);
      if (previous?.registry) throw new Error('Upgrade this release through its owning catalog');
      if (previous && compiled.document.version <= previous.document.version) throw new Error('An upgrade must increase the package revision');
      const record = installedPackage(compiled, scope, previous?.enabled ?? false, workspaceID);
      assertUniqueSkills(records, record);
      next.set(id, record);
    } else if (action === 'remove') {
      next.delete(id);
    } else {
      const enabled = action === 'enable';
      if (enabled === previous.enabled) return listing();
      next.set(id, installedPackage(previous, scope, enabled, workspaceID));
    }
    return commit(next);
  }

  return {
    dispatch(action, params) {
      if (closing) throw new Error('The skill package store is closing');
      if (action === 'installed') return tail.then(listing);
      if (action === 'scaffold') return { package: scaffold(params) };
      if (!['apply', 'install', 'install-markdown', 'upgrade', 'enable', 'disable', 'remove', 'export'].includes(action)) {
        throw new Error('Unknown skill package action');
      }
      const operation = tail.then(() => change(action, params));
      tail = operation.catch(() => {});
      return operation;
    },
    async close() {
      closing = true;
      removeTool();
      unregister();
      await tail;
    },
  };
}
