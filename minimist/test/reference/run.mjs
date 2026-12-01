#!/usr/bin/env node
// Runs the shared minimist conformance vectors through the vendored
// minimist@1.2.8 release and compares the parsed result with `cases.json`.
//
// Usage:
//   node test/reference/run.mjs            verify the JavaScript release
//   node test/reference/run.mjs --update   regenerate expected values
//
// The Zig counterpart is `test/conformance.test.zig`, which embeds the same
// `cases.json` and compares its typed tree against `expected`.

import fs from 'node:fs';
import path from 'node:path';
import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
import minimist from './minimist.js';

const directory = path.dirname(fileURLToPath(import.meta.url));
const casesPath = path.join(directory, 'cases.json');
const update = process.argv.includes('--update');

if (!fs.existsSync(casesPath)) {
  console.error(`missing ${casesPath}`);
  process.exit(1);
}

const document = JSON.parse(fs.readFileSync(casesPath, 'utf8'));
if (document.upstream !== 'minimist@1.2.8') {
  console.error(`unexpected upstream marker: ${document.upstream}`);
  process.exit(1);
}
if (!Array.isArray(document.cases) || document.cases.length === 0) {
  console.error('cases.json contains no cases');
  process.exit(1);
}

function buildOptions(raw = {}, unknown) {
  const options = {};
  if (raw.boolean !== undefined) options.boolean = raw.boolean;
  if (raw.string !== undefined) options.string = raw.string;
  if (raw.alias !== undefined) options.alias = raw.alias;
  if (raw.default !== undefined) options.default = raw.default;
  if (raw.stopEarly !== undefined) options.stopEarly = raw.stopEarly;
  if (raw['--'] !== undefined) options['--'] = raw['--'];
  if (unknown) options.unknown = unknown;
  return options;
}

// `cases.json` only carries JSON-expressible values. Normalising with the
// JSON round-trip also drops array expando properties that the prototype
// pollution vectors create; the Zig tree has no place for them, so both
// implementations are compared on the JSON representation.
function jsonValue(value) {
  return JSON.parse(JSON.stringify(value));
}

const failures = [];
let updated = 0;

for (const testCase of document.cases) {
  const calls = [];
  const unknown = testCase.unknown
    ? (arg) => {
        calls.push(arg);
        return testCase.unknown.returns !== false;
      }
    : undefined;
  const actual = minimist(testCase.argv, buildOptions(testCase.options, unknown));
  const actualJson = jsonValue(actual);

  if (update) {
    testCase.expected = actualJson;
    if (testCase.unknown) testCase.unknownCalls = calls;
    updated += 1;
    continue;
  }

  try {
    assert.deepStrictEqual(actualJson, testCase.expected);
    assert.deepStrictEqual(calls, testCase.unknownCalls ?? []);
  } catch (error) {
    failures.push({ name: testCase.name, error });
  }
}

if (update) {
  fs.writeFileSync(casesPath, `${JSON.stringify(document, null, 2)}\n`);
  console.log(`updated ${updated} minimist@1.2.8 cases in ${path.relative(process.cwd(), casesPath)}`);
  process.exit(0);
}

if (failures.length > 0) {
  for (const failure of failures) {
    console.error(`not ok - ${failure.name}`);
    console.error(String(failure.error.message).split('\n').map((line) => `  ${line}`).join('\n'));
  }
  console.error(`\n${failures.length} of ${document.cases.length} minimist@1.2.8 cases failed`);
  process.exit(1);
}

console.log(`ok - ${document.cases.length} minimist@1.2.8 conformance cases`);
