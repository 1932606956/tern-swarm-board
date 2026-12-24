import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const HOOK_SCRIPT = path.resolve(__dirname, '..', 'agy-plugin', 'scripts', 'swarm-board-hook.mjs');

function makeTempDir() {
  return fs.mkdtempSync(path.join(os.tmpdir(), 'tern-swarm-hook-test-'));
}

function runHook(eventName, stdinData, envOverrides = {}) {
  const env = { ...process.env };
  delete env.TERN_PANE;
  delete env.ANTIGRAVITY_CONVERSATION_ID;
  delete env.ANTIGRAVITY_ROOT_CONVERSATION_ID;
  delete env.TERN_SWARM_BOARD_BINDINGS;
  Object.assign(env, envOverrides);
  const input = typeof stdinData === 'string' ? stdinData : JSON.stringify(stdinData ?? {});
  const res = spawnSync(process.execPath, [HOOK_SCRIPT, eventName], {
    input,
    encoding: 'utf8',
    env,
  });
  return res;
}

function readJson(filePath) {
  return JSON.parse(fs.readFileSync(filePath, 'utf8'));
}

test('SessionStart writes pane binding and PreToolUse updates swarm fields', () => {
  const dir = makeTempDir();
  const bindingsPath = path.join(dir, 'bindings.json');
  try {
    const startRes = runHook(
      'SessionStart',
      { conversationId: 'conv-coord-1', cwd: dir },
      { TERN_PANE: '19', TERN_SWARM_BOARD_BINDINGS: bindingsPath },
    );
    assert.equal(startRes.status, 0);
    assert.equal(startRes.stdout, '{}\n');

    const afterStart = readJson(bindingsPath);
    assert.equal(afterStart.version, 1);
    const entry1 = afterStart.panes['19'];
    assert.equal(entry1.conversation_id, 'conv-coord-1');
    assert.equal(entry1.cwd, path.resolve(dir));
    assert.ok(entry1.updated_at_ms > 0);
    assert.equal(entry1.swarm_active_at_ms, 0);
    assert.equal(entry1.last_swarm_action, '');
    assert.equal(entry1.board_request_seq, 0);

    const toolRes = runHook(
      'PreToolUse',
      {
        conversationId: 'conv-coord-1',
        toolCall: { name: 'swarm', args: { action: 'add', name: 'worker-a' } },
      },
      { TERN_PANE: '19', TERN_SWARM_BOARD_BINDINGS: bindingsPath },
    );
    assert.equal(toolRes.status, 0);
    assert.equal(toolRes.stdout, '{"decision":"allow"}\n');

    const afterTool = readJson(bindingsPath);
    const entry2 = afterTool.panes['19'];
    assert.ok(entry2.swarm_active_at_ms > 0);
    assert.equal(entry2.last_swarm_action, 'add');
    assert.equal(entry2.cwd, path.resolve(dir));

    // Seed board_request_seq to verify preservation across PreInvocation.
    afterTool.panes['19'].board_request_seq = 42;
    fs.writeFileSync(bindingsPath, JSON.stringify(afterTool), 'utf8');

    const invRes = runHook(
      'PreInvocation',
      { conversationId: 'conv-coord-1' },
      { TERN_PANE: '19', TERN_SWARM_BOARD_BINDINGS: bindingsPath },
    );
    assert.equal(invRes.status, 0);
    assert.equal(invRes.stdout, '{}\n');

    const afterInv = readJson(bindingsPath).panes['19'];
    assert.equal(afterInv.swarm_active_at_ms, entry2.swarm_active_at_ms);
    assert.equal(afterInv.last_swarm_action, 'add');
    assert.equal(afterInv.board_request_seq, 42);
    assert.equal(afterInv.cwd, path.resolve(dir));

    // No temp files left behind.
    const leftoverTmp = fs.readdirSync(dir).filter((name) => name.endsWith('.tmp'));
    assert.deepEqual(leftoverTmp, []);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('changing conversation_id resets swarm tracking fields', () => {
  const dir = makeTempDir();
  const bindingsPath = path.join(dir, 'bindings.json');
  try {
    runHook(
      'PreToolUse',
      {
        conversationId: 'conv-old',
        cwd: dir,
        toolCall: { name: 'swarm', args: {} },
      },
      { TERN_PANE: '7', TERN_SWARM_BOARD_BINDINGS: bindingsPath },
    );
    const first = readJson(bindingsPath).panes['7'];
    assert.equal(first.last_swarm_action, 'swarm');
    assert.ok(first.swarm_active_at_ms > 0);

    // Manually set board_request_seq before switching conversation.
    const seeded = readJson(bindingsPath);
    seeded.panes['7'].board_request_seq = 9;
    fs.writeFileSync(bindingsPath, JSON.stringify(seeded), 'utf8');

    const res = runHook(
      'SessionStart',
      { conversationId: 'conv-new', workspacePaths: [path.join(dir, 'sub')] },
      { TERN_PANE: '7', TERN_SWARM_BOARD_BINDINGS: bindingsPath },
    );
    assert.equal(res.status, 0);
    const second = readJson(bindingsPath).panes['7'];
    assert.equal(second.conversation_id, 'conv-new');
    assert.equal(second.cwd, path.resolve(dir, 'sub'));
    assert.equal(second.swarm_active_at_ms, 0);
    assert.equal(second.last_swarm_action, '');
    assert.equal(second.board_request_seq, 0);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('worker process never overwrites coordinator pane binding', () => {
  const dir = makeTempDir();
  const bindingsPath = path.join(dir, 'bindings.json');
  try {
    // Coordinator writes normally when ROOT == conversationId.
    const coordRes = runHook(
      'SessionStart',
      { conversationId: 'coord-uuid', cwd: dir },
      {
        TERN_PANE: '12',
        ANTIGRAVITY_ROOT_CONVERSATION_ID: 'coord-uuid',
        TERN_SWARM_BOARD_BINDINGS: bindingsPath,
      },
    );
    assert.equal(coordRes.status, 0);
    assert.equal(readJson(bindingsPath).panes['12'].conversation_id, 'coord-uuid');

    // Worker with differing ROOT must be ignored.
    const workerRes = runHook(
      'PreToolUse',
      {
        conversationId: 'worker-uuid',
        cwd: path.join(dir, 'worker'),
        toolCall: { name: 'swarm', args: { action: 'add' } },
      },
      {
        TERN_PANE: '12',
        ANTIGRAVITY_ROOT_CONVERSATION_ID: 'coord-uuid',
        TERN_SWARM_BOARD_BINDINGS: bindingsPath,
      },
    );
    assert.equal(workerRes.status, 0);
    assert.equal(workerRes.stdout, '{"decision":"allow"}\n');

    const preserved = readJson(bindingsPath).panes['12'];
    assert.equal(preserved.conversation_id, 'coord-uuid');
    assert.equal(preserved.swarm_active_at_ms, 0);
    assert.equal(preserved.last_swarm_action, '');
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('skips writes for invalid TERN_PANE or missing conversationId', () => {
  const dir = makeTempDir();
  const bindingsPath = path.join(dir, 'bindings.json');
  try {
    for (const badPane of ['', 'abc', '-1', '12a', ' 12 ']) {
      // Note: ' 12 ' trims to valid numeric; only test truly non-numeric values below.
      if (badPane.trim() === '12') continue;
      const res = runHook(
        'SessionStart',
        { conversationId: 'conv-1', cwd: dir },
        { TERN_PANE: badPane, TERN_SWARM_BOARD_BINDINGS: bindingsPath },
      );
      assert.equal(res.status, 0);
      assert.equal(res.stdout, '{}\n');
      assert.equal(fs.existsSync(bindingsPath), false);
    }

    const noConv = runHook(
      'SessionStart',
      { cwd: dir },
      { TERN_PANE: '10', TERN_SWARM_BOARD_BINDINGS: bindingsPath },
    );
    assert.equal(noConv.status, 0);
    assert.equal(fs.existsSync(bindingsPath), false);

    // Env fallback works when stdin omits conversationId.
    const envFallback = runHook(
      'PreInvocation',
      { cwd: dir },
      {
        TERN_PANE: '10',
        ANTIGRAVITY_CONVERSATION_ID: 'conv-from-env',
        TERN_SWARM_BOARD_BINDINGS: bindingsPath,
      },
    );
    assert.equal(envFallback.status, 0);
    assert.equal(readJson(bindingsPath).panes['10'].conversation_id, 'conv-from-env');
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('prunes stale entries older than 7 days and survives corrupt files', () => {
  const dir = makeTempDir();
  const bindingsPath = path.join(dir, 'bindings.json');
  try {
    const now = Date.now();
    const eightDaysMs = 8 * 24 * 60 * 60 * 1000;
    const oneHourMs = 60 * 60 * 1000;
    fs.writeFileSync(
      bindingsPath,
      JSON.stringify({
        version: 1,
        panes: {
          '1': { conversation_id: 'stale', updated_at_ms: now - eightDaysMs },
          '2': { conversation_id: 'fresh', updated_at_ms: now - oneHourMs },
          '3': 'bad-entry',
        },
      }),
      'utf8',
    );

    const res = runHook(
      'SessionStart',
      { conversationId: 'new-conv', cwd: dir },
      { TERN_PANE: '9', TERN_SWARM_BOARD_BINDINGS: bindingsPath },
    );
    assert.equal(res.status, 0);
    const data = readJson(bindingsPath);
    assert.equal(data.panes['1'], undefined);
    assert.equal(data.panes['3'], undefined);
    assert.equal(data.panes['2'].conversation_id, 'fresh');
    assert.equal(data.panes['9'].conversation_id, 'new-conv');

    // Corrupt existing bindings + invalid stdin JSON still exit 0 cleanly.
    fs.writeFileSync(bindingsPath, '{not-json', 'utf8');
    const corruptPreTool = runHook('PreToolUse', '{broken-stdin', {
      TERN_PANE: '9',
      ANTIGRAVITY_CONVERSATION_ID: 'recovered',
      TERN_SWARM_BOARD_BINDINGS: bindingsPath,
    });
    assert.equal(corruptPreTool.status, 0);
    assert.equal(corruptPreTool.stdout, '{"decision":"allow"}\n');
    assert.equal(readJson(bindingsPath).panes['9'].conversation_id, 'recovered');

    // Unknown event outputs {} and exits 0.
    const unknown = runHook('Stop', {}, { TERN_PANE: '9', TERN_SWARM_BOARD_BINDINGS: bindingsPath });
    assert.equal(unknown.status, 0);
    assert.equal(unknown.stdout, '{}\n');
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('non-swarm PreToolUse preserves existing swarm action and timestamp', () => {
  const dir = makeTempDir();
  const bindingsPath = path.join(dir, 'bindings.json');
  try {
    runHook(
      'PreToolUse',
      { conversationId: 'c1', cwd: dir, toolCall: { name: 'swarm', args: { action: 'title' } } },
      { TERN_PANE: '5', TERN_SWARM_BOARD_BINDINGS: bindingsPath },
    );
    const before = readJson(bindingsPath).panes['5'];
    runHook(
      'PreToolUse',
      { conversationId: 'c1', toolCall: { name: 'read_file', args: { Path: 'a.txt' } } },
      { TERN_PANE: '5', TERN_SWARM_BOARD_BINDINGS: bindingsPath },
    );
    const after = readJson(bindingsPath).panes['5'];
    assert.equal(after.last_swarm_action, 'title');
    assert.equal(after.swarm_active_at_ms, before.swarm_active_at_ms);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
