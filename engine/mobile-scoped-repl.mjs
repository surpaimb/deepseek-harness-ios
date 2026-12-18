/*
 * Declaration scanning and scope-copying semantics adapted from DeepSeek Harness
 * 0.3.0-rc.2, packages/ptc-runtime/ptc-runtime-node/src/evaluators/scoped-repl.ts.
 *
 * Copyright (c) 2026 DeepSeek
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */

import { stripTypeScriptTypes } from 'node:module';
import { getLineInfo, parse } from 'acorn';

const reservedPrefix = '__$binding_';
const bindingValues = `${reservedPrefix}vals`;
const registerBindings = `${reservedPrefix}register`;
const strictPrefix = '"use strict";\n';
const maxBindings = 128;
const maxSourceBytes = 32 * 1024;
const maxGeneratedBytes = 64 * 1024;

function recordPattern(pattern, kind, declarations) {
  switch (pattern.type) {
    case 'Identifier':
      if (kind !== 'var' || declarations.get(pattern.name) !== 'function') declarations.set(pattern.name, kind);
      break;
    case 'ObjectPattern':
      for (const field of pattern.properties) recordPattern(field.type === 'RestElement' ? field.argument : field.value, kind, declarations);
      break;
    case 'ArrayPattern':
      for (const element of pattern.elements) if (element) recordPattern(element, kind, declarations);
      break;
    case 'AssignmentPattern': recordPattern(pattern.left, kind, declarations); break;
    case 'RestElement': recordPattern(pattern.argument, kind, declarations); break;
  }
}

function recordVariables(declaration, declarations) {
  for (const { id } of declaration.declarations) recordPattern(id, declaration.kind, declarations);
}

// Only var crosses a statement block. Functions, classes and static blocks
// create their own scopes and are intentionally never visited here.
function recordHoistedVariables(statement, declarations) {
  switch (statement?.type) {
    case 'VariableDeclaration':
      if (statement.kind === 'var') recordVariables(statement, declarations);
      break;
    case 'BlockStatement':
      for (const child of statement.body) recordHoistedVariables(child, declarations);
      break;
    case 'IfStatement':
      recordHoistedVariables(statement.consequent, declarations);
      recordHoistedVariables(statement.alternate, declarations);
      break;
    case 'ForStatement':
      recordHoistedVariables(statement.init, declarations);
      recordHoistedVariables(statement.body, declarations);
      break;
    case 'ForInStatement':
    case 'ForOfStatement':
      recordHoistedVariables(statement.left, declarations);
      recordHoistedVariables(statement.body, declarations);
      break;
    case 'WhileStatement':
    case 'DoWhileStatement':
    case 'LabeledStatement': recordHoistedVariables(statement.body, declarations); break;
    case 'TryStatement':
      recordHoistedVariables(statement.block, declarations);
      recordHoistedVariables(statement.handler?.body, declarations);
      recordHoistedVariables(statement.finalizer, declarations);
      break;
    case 'SwitchStatement':
      for (const branch of statement.cases) {
        for (const child of branch.consequent) recordHoistedVariables(child, declarations);
      }
      break;
  }
}

function positionedError(code, offset, message) {
  const { line, column } = getLineInfo(code, Math.max(0, offset));
  return new SyntaxError(`${message} (${line}:${column + 1})`);
}

function scanProgram(code) {
  const reserved = code.indexOf(reservedPrefix);
  if (reserved >= 0) throw positionedError(code, reserved, 'A scoped REPL name is reserved');
  let escapedReserved = -1;
  let statements;
  try {
    statements = parse(strictPrefix + code, {
      ecmaVersion: 'latest', sourceType: 'script', allowAwaitOutsideFunction: true,
      onToken(token) {
        if (escapedReserved < 0 && token.type.label === 'name' && token.value.startsWith(reservedPrefix)) {
          escapedReserved = token.start - strictPrefix.length;
        }
      },
    }).body.slice(1);
  } catch (error) {
    if (!Number.isInteger(error?.pos)) throw new SyntaxError('The scoped REPL program could not be parsed');
    const detail = error.message.replace(/ \(\d+:\d+\)$/, '');
    throw positionedError(code, error.pos - strictPrefix.length, detail);
  }
  if (escapedReserved >= 0) throw positionedError(code, escapedReserved, 'A scoped REPL name is reserved');
  const declarations = new Map();
  for (const statement of statements) {
    if (statement.type === 'VariableDeclaration') recordVariables(statement, declarations);
    else if (statement.type === 'FunctionDeclaration') recordPattern(statement.id, 'function', declarations);
    else if (statement.type === 'ClassDeclaration') recordPattern(statement.id, 'class', declarations);
    else recordHoistedVariables(statement, declarations);
  }
  if (declarations.has('await')) throw new SyntaxError('Await is reserved in a scoped REPL declaration');
  const last = statements.findLast(statement => statement.type !== 'EmptyStatement');
  return { declarations, finalExpression: last?.type === 'ExpressionStatement' ? last : undefined };
}

function boxCompletion(code, finalExpression) {
  if (!finalExpression) return code;
  const offset = strictPrefix.length;
  const start = finalExpression.start - offset;
  const expressionStart = finalExpression.expression.start - offset;
  const expressionEnd = finalExpression.expression.end - offset;
  return code.slice(0, start) + 'return ' + code.slice(start, expressionStart)
    + '{ __proto__: null, value: (' + code.slice(expressionStart, expressionEnd) + ') }' + code.slice(expressionEnd);
}

/**
 * Build an async body for an isolated QuickJS turn. Previous bindings contain
 * names and kinds only. QuickJS snapshots the indexed values and supplies a
 * private registration function for the current binding getters.
 */
export function compileMobileScopedRepl(source, previousBindings = [], { discardCompletion = false } = {}) {
  if (typeof source !== 'string' || Buffer.byteLength(source) > maxSourceBytes) {
    throw new SyntaxError('The scoped REPL program exceeds the source budget');
  }
  if (source.startsWith('#!')) throw new SyntaxError('Hashbang lines are unavailable in a scoped REPL program');
  if (previousBindings.length > maxBindings) throw new SyntaxError('The scoped REPL binding budget was exceeded');
  let code;
  try {
    code = stripTypeScriptTypes(source, { mode: 'strip' });
  } catch (error) {
    const detail = typeof error?.message === 'string' ? ` ${error.message.slice(0, 200)}` : '';
    throw new SyntaxError(`The scoped REPL program must use valid erasable TypeScript syntax.${detail}`);
  }
  const { declarations, finalExpression } = scanProgram(code);
  const carryIndices = [];
  const copied = [];
  const copies = [];
  for (const [index, binding] of previousBindings.entries()) {
    const current = declarations.get(binding.name);
    if (current !== undefined && current !== 'var') continue;
    const keyword = binding.kind === 'var' || current === 'var' ? 'var' : 'let';
    copies.push(`${keyword} ${binding.name} = ${bindingValues}[${carryIndices.length}];`);
    carryIndices.push(index);
    if (current === undefined) copied.push(binding);
  }
  const bindings = [...copied, ...Array.from(declarations, ([name, kind]) => ({ name, kind }))];
  if (bindings.length > maxBindings) throw new SyntaxError('The scoped REPL binding budget was exceeded');
  const getters = bindings.map(({ name }) => `() => ${name}`);
  const prefix = [strictPrefix.trimEnd(), ...copies, `${registerBindings}(${getters.join(', ')});`].join(' ');
  const compiled = `${prefix}\n${discardCompletion ? code : boxCompletion(code, finalExpression)}\n`;
  if (Buffer.byteLength(compiled) > maxGeneratedBytes) throw new SyntaxError('The scoped REPL program exceeds its compiled source budget');
  return { source: compiled, bindings, carryIndices };
}
