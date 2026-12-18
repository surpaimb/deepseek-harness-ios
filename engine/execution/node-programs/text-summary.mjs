import { createHash } from 'node:crypto';

export default function textSummary({ args, stdin, files }) {
  if (args.length > 1 || (args.length === 1 && !Object.hasOwn(files, args[0]))) {
    process.stderr.write('Use stdin or select one workspace file as an input.\n');
    return 2;
  }
  const text = args.length === 0 ? stdin : files[args[0]];
  const lines = text === '' ? 0 : text.split('\n').length - Number(text.endsWith('\n'));
  process.stdout.write(JSON.stringify({
    bytes: Buffer.byteLength(text),
    lines,
    sha256: createHash('sha256').update(text).digest('hex'),
  }) + '\n');
  return 0;
}
