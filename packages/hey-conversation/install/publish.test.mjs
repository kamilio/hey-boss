import assert from 'node:assert/strict';
import {execFileSync, spawnSync} from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {test} from 'node:test';

const source = fileURLToPath(new URL('../publish.sh', import.meta.url));

function fixture(t, bundles) {
  const root = fs.mkdtempSync(path.join(path.dirname(source), '.publish-test.'));
  t.after(() => fs.rmSync(root, {recursive: true, force: true}));
  fs.copyFileSync(source, path.join(root, 'publish.sh'));
  fs.mkdirSync(path.join(root, 'bin'));
  fs.mkdirSync(path.join(root, '.build'));
  const app = path.join(root, 'Payload/HeyConversation.app');
  for (const [relative, identifier] of [['', 'local.hey-boss.conversation'], ...bundles]) {
    const directory = path.join(app, relative);
    fs.mkdirSync(directory, {recursive: true});
    fs.writeFileSync(path.join(directory, 'Info.plist'), `<?xml version="1.0"?>
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>${identifier}</string></dict></plist>`);
  }
  execFileSync('zip', ['-qry', 'fixture.ipa', 'Payload'], {cwd: root});
  fs.rmSync(path.join(root, 'Payload'), {recursive: true});
  fs.writeFileSync(path.join(root, 'package.sh'), '#!/bin/bash\ncp fixture.ipa .build/HeyConversation.ipa\n', {mode: 0o755});
  // Stop at the credential boundary: never sign, read real secrets, or publish.
  fs.writeFileSync(path.join(root, 'bin/hey-boss'), '#!/bin/bash\nfind .build -type d \\( -name "*.appex" -o -name "*.app" \\) > signing-bundles\nexit 73\n', {mode: 0o755});
  fs.writeFileSync(path.join(root, 'bin/zsign'), '#!/bin/bash\nexit 74\n', {mode: 0o755});
  return {
    root,
    run: (...args) => spawnSync('/bin/bash', ['publish.sh', ...args], {
      cwd: root, encoding: 'utf8', env: {...process.env, PATH: `${root}/bin:${process.env.PATH}`},
    }),
  };
}

const extensions = [
  ['PlugIns/HeyReadAloud.appex', 'local.hey-boss.conversation.read-aloud'],
  ['PlugIns/HeyConversationWidgets.appex', 'local.hey-boss.conversation.widgets'],
];

test('full release refuses extensions before credentials or signing', t => {
  const {root, run} = fixture(t, extensions);
  const result = run();
  assert.equal(result.status, 1);
  for (const [, identifier] of extensions) assert.ok(result.stderr.includes(identifier));
  assert.match(result.stderr, /matching profiles and per-bundle entitlements/);
  assert.match(result.stderr, /--app-only/);
  assert.equal(fs.existsSync(path.join(root, 'signing-bundles')), false);
  assert.deepEqual(fs.readdirSync(path.join(root, '.build')), ['HeyConversation.ipa']);
});

test('explicit app-only release removes only signing-copy bundles and reports omissions', t => {
  const {root, run} = fixture(t, [...extensions, ['Watch/Companion.app', 'local.hey-boss.conversation.watch']]);
  const result = run('--app-only');
  assert.equal(result.status, 73);
  assert.match(result.stderr, /omitting HeyReadAloud.appex/);
  assert.match(result.stderr, /omitting HeyConversationWidgets.appex/);
  assert.match(result.stderr, /omitting Companion.app/);
  assert.match(result.stderr, /features will be unavailable/);
  assert.match(fs.readFileSync(path.join(root, 'signing-bundles'), 'utf8'), /^\.build\/signing\.[^/]+\/app\/Payload\/HeyConversation.app\n$/);
  assert.deepEqual(fs.readFileSync(path.join(root, '.build/HeyConversation.ipa')), fs.readFileSync(path.join(root, 'fixture.ipa')));
  assert.deepEqual(fs.readdirSync(path.join(root, '.build')), ['HeyConversation.ipa']);
});

test('existing app without extensions still reaches signing unchanged', t => {
  const {run} = fixture(t, []);
  const result = run();
  assert.equal(result.status, 73);
  assert.equal(result.stderr, '');
});

test('invalid arguments stop before building', t => {
  const {root, run} = fixture(t, extensions);
  assert.equal(run('--app-only', '--unexpected').status, 1);
  assert.deepEqual(fs.readdirSync(path.join(root, '.build')), []);
});
