import { lstat } from 'node:fs/promises';
import { join, relative } from 'node:path';
import { canonicalDirectory, contains } from './workspace.mjs';

const uuid = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}';
const containerParent = `(?:/private/var/mobile|/.+/CoreSimulator/Devices/${uuid}/data)/Containers/Data/Application`;
const applicationHome = new RegExp(`^(${containerParent})/(${uuid})(?=/|$)`, 'iu');

export async function sandboxWorkspaceRebase(home, workspace, privateData) {
  const unchanged = snapshot => snapshot;
  if (home === undefined) return unchanged;
  const anchor = await canonicalDirectory(home);
  const current = applicationHome.exec(anchor);
  if (!current || current[0] !== anchor || workspace === anchor || privateData === anchor ||
      !contains(anchor, workspace) || !contains(anchor, privateData)) return unchanged;
  const suffix = relative(anchor, workspace);

  return async (snapshot, forWrite) => {
    const otherWorkspace = () => {
      if (forWrite) throw new Error('The session belongs to another workspace');
      return snapshot;
    };
    // Storage is already private to the scoped account. Require the identical
    // workspace path in an earlier container of the same device and storage class.
    const storedWorkspace = snapshot.workspace ?? snapshot.header.cwd;
    if (storedWorkspace === workspace || (snapshot.workspace === undefined &&
        typeof storedWorkspace === 'string' && contains(workspace, storedWorkspace))) return snapshot;
    if (typeof storedWorkspace !== 'string') return otherWorkspace();
    const previous = applicationHome.exec(storedWorkspace);
    if (!previous || previous[1] !== current[1] || join(previous[0], suffix) !== storedWorkspace) return otherWorkspace();
    const oldContainerStillPresent = await lstat(previous[0]).then(() => true, error => {
      if (error.code === 'ENOENT' || error.code === 'EACCES' || error.code === 'EPERM') return false;
      throw error;
    });
    if (oldContainerStillPresent) return otherWorkspace();
    const move = path => typeof path === 'string' && contains(storedWorkspace, path)
      ? join(workspace, relative(storedWorkspace, path)) : path;
    if (snapshot.header.cwd !== undefined && move(snapshot.header.cwd) === snapshot.header.cwd) return otherWorkspace();
    return {
      ...snapshot,
      header: { ...snapshot.header, ...(snapshot.header.cwd === undefined ? {} : { cwd: move(snapshot.header.cwd) }) },
      workspace,
      events: snapshot.events.map(event => event.type === 'workspace-root/change'
        ? { ...event, data: { ...event.data, cwd: move(event.data.cwd) } } : event),
    };
  };
}
