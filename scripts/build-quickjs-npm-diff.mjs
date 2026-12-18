#!/usr/bin/env node
import { run } from '../tooling/quickjs-npm/build.mjs';

await run(process.argv.slice(2), 'diff');
