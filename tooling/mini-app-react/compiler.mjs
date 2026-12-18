import { parse } from 'acorn';
import { transform } from 'sucrase';

export function compile(source, path) {
  const extension = path.split('.').at(-1).toLowerCase();
  const transforms = ['imports'];
  if (extension === 'ts' || extension === 'tsx') transforms.push('typescript');
  if (extension === 'jsx' || extension === 'tsx') transforms.push('jsx');
  const { code } = transform(source, {
    filePath: path,
    transforms,
    jsxRuntime: 'automatic',
    production: true,
    preserveDynamicImport: true,
  });

  // Inspect the lowered code as data. Only its literal CommonJS imports are
  // passed to the Swift resolver. Nothing from the source is evaluated here.
  const imports = new Set();
  const options = { ecmaVersion: 'latest', sourceType: 'script' };
  const stack = [parse(code, options)];
  parse(`'use strict'; (function (module, exports, require) {\n${code}\n});`, options);
  while (stack.length > 0) {
    const node = stack.pop();
    if (node.type === 'ImportExpression') throw new Error('Dynamic imports are unavailable');
    if (node.type === 'CallExpression' && node.callee.type === 'Identifier' && node.callee.name === 'require') {
      const [specifier] = node.arguments;
      if (node.arguments.length !== 1 || specifier.type !== 'Literal' || typeof specifier.value !== 'string') {
        throw new Error('Use static, literal imports');
      }
      imports.add(specifier.value);
    }
    for (const value of Object.values(node)) {
      if (Array.isArray(value)) {
        for (const child of value) if (child?.type) stack.push(child);
      } else if (value?.type) {
        stack.push(value);
      }
    }
  }
  return JSON.stringify({ code, imports: [...imports].sort() });
}
