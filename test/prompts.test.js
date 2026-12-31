'use strict';
const {test} = require('node:test');
const {execFileSync} = require('node:child_process');
const path = require('node:path');

test('only the optional Dart fix prompt expires and stale answers cannot wake a new server', () => {
  execFileSync('dart', [path.join(__dirname, 'prompts.dart')], {timeout: 30000});
});
