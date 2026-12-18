import { parseDocument } from 'yaml';

export default function yamlToJSON({ args, stdin, files }) {
  if (args.length > 1 || (args.length === 1 && !Object.hasOwn(files, args[0]))) {
    process.stderr.write('Use stdin or select one workspace file as an input.\n');
    return 2;
  }
  const text = args.length === 0 ? stdin : files[args[0]];
  try {
    const document = parseDocument(text, { strict: true, uniqueKeys: true });
    if (document.errors.length > 0 || document.warnings.length > 0) throw new Error('Invalid YAML');
    process.stdout.write(JSON.stringify(document.toJS({ maxAliasCount: 0 }), null, 2) + '\n');
    return 0;
  } catch {
    process.stderr.write('Unable to convert the input to JSON. Use one YAML document with no aliases or unknown tags.\n');
    return 1;
  }
}
