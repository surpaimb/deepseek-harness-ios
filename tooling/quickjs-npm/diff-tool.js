function resultFor(args) {
  if (typeof args !== 'object' || args === null || Array.isArray(args) ||
      typeof args.operation !== 'string' || typeof args.before !== 'string') {
    return { ok: false, error: 'invalid_arguments' };
  }
  const body = args.operation === 'apply' ? 'patch' : 'after';
  if (typeof args[body] !== 'string' || Object.keys(args).length !== 3) {
    return { ok: false, error: 'invalid_arguments' };
  }
  if (args.before.length + args[body].length > 12_000) return { ok: false, error: 'input_limit' };

  const limits = { maxEditLength: 400, timeout: 250 };
  switch (args.operation) {
    case 'lines': {
      const changes = diff.diffLines(args.before, args.after, limits);
      return changes === undefined ? { ok: false, error: 'comparison_limit' } : { ok: true, changes };
    }
    case 'unified': {
      const patch = diff.createTwoFilesPatch('before', 'after', args.before, args.after, '', '', limits);
      return patch === undefined ? { ok: false, error: 'comparison_limit' } : { ok: true, patch };
    }
    case 'apply': {
      try {
        const text = diff.applyPatch(args.before, args.patch, { fuzzFactor: 0, autoConvertLineEndings: false });
        return text === false ? { ok: false, error: 'patch_conflict' } : { ok: true, text };
      } catch {
        return { ok: false, error: 'invalid_patch' };
      }
    }
    default:
      return { ok: false, error: 'unknown_operation' };
  }
}

function utf8Size(value) {
  let bytes = 0;
  for (const character of value) {
    const scalar = character.codePointAt(0);
    bytes += scalar < 0x80 ? 1 : scalar < 0x800 ? 2 : scalar < 0x10000 ? 3 : 4;
  }
  return bytes;
}

let args;
try { args = JSON.parse(input); } catch { /* Treated as invalid arguments. */ }
const output = JSON.stringify(resultFor(args));
// QuickJS adds one newline to stdout. Report an error as complete JSON instead of truncating it.
print(utf8Size(output) <= 8191 ? output : '{"ok":false,"error":"output_limit"}');
