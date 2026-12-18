import assert from 'node:assert/strict';
import { test } from 'node:test';
import { compileMobileScopedRepl } from '../mobile-scoped-repl.mjs';

test('scoped PTC compiler records top-level declarations and only hoisted block variables', () => {
  const compilation = compileMobileScopedRepl(`
    type Count = number;
    let count: Count = 1;
    const { member: [first, ...remaining], missing: alternate = 2, ...other } = data;
    if (count) { var conditional = 3; let blockOnly = 4; }
    for (var iteration = 0; iteration < 1; iteration++) { var loopValue; }
    for (var [entry] of []) {}
    try { throw null; } catch (innerError) { var caught; } finally { var cleaned; }
    switch (count) { case 1: var branch; break; }
    function read() { var functionOnly = 5; return functionOnly; }
    var read;
    class Counter { static { var staticOnly = 9; } }
    await tools.read_workspace_text({ path: "a.txt" });
  `, [], { discardCompletion: true });
  assert.deepEqual(compilation.bindings.map(({ name, kind }) => [name, kind]), [
    ['count', 'let'], ['first', 'const'], ['remaining', 'const'], ['alternate', 'const'], ['other', 'const'],
    ['conditional', 'var'], ['iteration', 'var'], ['loopValue', 'var'], ['entry', 'var'],
    ['caught', 'var'], ['cleaned', 'var'], ['branch', 'var'], ['read', 'function'], ['Counter', 'class'],
  ]);
  assert.deepEqual(compilation.carryIndices, []);
  assert.doesNotMatch(compilation.source, /type Count|: Count/);
  assert.match(compilation.source, /__\$binding_register\(\(\) => count/);
  assert.match(compilation.source, /\(\) => read, \(\) => Counter\);/);
  assert.match(compilation.source, /await tools\.read_workspace_text/);
});

test('scoped PTC compiler copies prior values in indexed order and permits redeclarations', () => {
  const first = compileMobileScopedRepl('var saved = 1; const increment = 2; let replaced = 3; function read() { return saved; }');
  const after = compileMobileScopedRepl('var saved; class replaced {}; const added = await read();', first.bindings);
  assert.deepEqual(after.carryIndices, [0, 1, 3]);
  assert.deepEqual(after.bindings.map(({ name, kind }) => [name, kind]), [
    ['increment', 'const'], ['read', 'function'], ['saved', 'var'], ['replaced', 'class'], ['added', 'const'],
  ]);
  assert.match(after.source, /var saved = __\$binding_vals\[0\]; let increment = __\$binding_vals\[1\]; let read = __\$binding_vals\[2\];/);
  assert.match(after.source, /__\$binding_register\(\(\) => increment, \(\) => read, \(\) => saved, \(\) => replaced, \(\) => added\);/);
  assert.doesNotMatch(after.source, /let replaced = __\$binding_vals/);
  assert.equal(compileMobileScopedRepl('').source, '"use strict"; __$binding_register();\n\n');
});

test('scoped PTC compiler boxes only the last expression without awaiting it', () => {
  const code = 'let n = 2;\n(\n  Promise.resolve(n) /* trailing expression comment */\n);;; // final comment';
  const compiled = compileMobileScopedRepl(code).source;
  assert.match(compiled, /return \(\n  \{ __proto__: null, value: \(Promise\.resolve\(n\)\) \} \/\* trailing expression comment \*\/\n\);;; \/\/ final comment\n$/);
  assert.doesNotMatch(compileMobileScopedRepl(code, [], { discardCompletion: true }).source, /return \(/);
  assert.doesNotMatch(compileMobileScopedRepl('8; const n = 2;').source, /return/);
});

test('scoped PTC compiler rejects reserved identifiers, function-body return and unsupported syntax', () => {
  assert.throws(() => compileMobileScopedRepl('let __$binding_vals = 1;'), /reserved/);
  assert.throws(() => compileMobileScopedRepl(String.raw`let _\u005f$binding_register = 1;`), /reserved/);
  assert.throws(() => compileMobileScopedRepl(String.raw`class Scope { read() { return \u005f\u005f$binding_vals } }`), /reserved/);
  assert.throws(() => compileMobileScopedRepl('return 42;'), /Return statement is not allowed/);
  assert.throws(() => compileMobileScopedRepl('import fs from "fs";'), SyntaxError);
  assert.throws(() => compileMobileScopedRepl('enum Color { Red }'), /erasable TypeScript/);
  assert.throws(() => compileMobileScopedRepl('#!/usr/bin/env node\nlet n = 1;'), /Hashbang/);
  assert.throws(() => compileMobileScopedRepl('let value = 1;\ndelete value;'), /\(2:1\)/);
  assert.throws(() => compileMobileScopedRepl('let await;'), /Await is reserved/);
});

test('scoped PTC compiler bounds accumulated names and generated source', () => {
  const first = compileMobileScopedRepl(Array.from({ length: 128 }, (_, index) => `let item${index};`).join('\n'));
  assert.equal(first.bindings.length, 128);
  assert.throws(() => compileMobileScopedRepl('let overflow;', first.bindings), /binding budget/);
  assert.equal(compileMobileScopedRepl('let item0;', first.bindings).bindings.length, 128);
  assert.throws(() => compileMobileScopedRepl(' '.repeat(32 * 1024 + 1)), /source budget/);
  const longBinding = compileMobileScopedRepl(`let ${'a'.repeat(22000)};`);
  assert.throws(() => compileMobileScopedRepl('/**' + 'x'.repeat(24000) + '*/', longBinding.bindings), /compiled source budget/);
});
