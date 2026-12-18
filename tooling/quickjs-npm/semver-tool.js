function check(args) {
  const invalid = { ok: false, error: 'invalid_arguments' };
  if (!args || typeof args !== 'object' || Array.isArray(args) || typeof args.range !== 'string' ||
      args.range.length > 256 || (args.includePrerelease !== undefined && typeof args.includePrerelease !== 'boolean')) return invalid;
  const key = args.operation === 'satisfies' ? 'version' : 'versions';
  if (Object.keys(args).some(field => !['operation', 'range', 'includePrerelease', key].includes(field))) return invalid;
  const version = value => typeof value === 'string' && value.length > 0 && value.length <= 128;
  const options = { includePrerelease: args.includePrerelease === true };
  if (args.operation === 'satisfies' && version(args.version)) {
    return { ok: true, value: semver.satisfies(args.version, args.range, options) };
  }
  if (args.operation === 'maxSatisfying' && Array.isArray(args.versions) && args.versions.length <= 128 && args.versions.every(version)) {
    return { ok: true, value: semver.maxSatisfying(args.versions, args.range, options) };
  }
  return invalid;
}

let args;
try { args = JSON.parse(input); } catch { /* Report invalid arguments. */ }
print(JSON.stringify(check(args)));
