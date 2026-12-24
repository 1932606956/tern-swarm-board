#!/usr/bin/env node
/**
 * Optional zero-dependency AGY hook for tern-swarm-board.
 *
 * Records pane-to-conversation bindings for P0 exact matching inside Tern.
 * Invoked by agy-plugin/hooks.json as:
 *   node ./scripts/swarm-board-hook.mjs <SessionStart|PreInvocation|PreToolUse>
 *
 * Guarantees:
 *  - Node built-ins only (fs, os, path).
 *  - Never blocks or exits non-zero.
 *  - PreToolUse always emits {"decision":"allow"}; other events emit {}.
 *  - Worker processes (ANTIGRAVITY_ROOT_CONVERSATION_ID != conversationId)
 *    never overwrite their coordinator's pane binding.
 */

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const EVENT_NAMES = new Set(['SessionStart', 'PreInvocation', 'PreToolUse']);
const PANE_ID_RE = /^\d+$/;
const STALE_MS = 7 * 24 * 60 * 60 * 1000;

function emit(payload) {
  try {
    process.stdout.write(`${JSON.stringify(payload ?? {})}\n`);
  } catch {
    // Never throw from a hook path.
  }
}

function fallbackFor(eventName) {
  return eventName === 'PreToolUse' ? { decision: 'allow' } : {};
}

function isPlainObject(value) {
  return Boolean(value) && typeof value === 'object' && !Array.isArray(value);
}

function isNonEmptyString(value) {
  return typeof value === 'string' && value.trim().length > 0;
}

function expandHome(raw) {
  if (raw === '~') {
    return os.homedir();
  }
  if (raw.startsWith('~/') || raw.startsWith('~\\')) {
    return path.join(os.homedir(), raw.slice(2));
  }
  return raw;
}

function resolveBindingsPath() {
  const override = (process.env.TERN_SWARM_BOARD_BINDINGS || '').trim();
  if (override) {
    return path.resolve(expandHome(override));
  }
  if (process.platform === 'win32') {
    const base = (process.env.LOCALAPPDATA || '').trim() || path.join(os.homedir(), 'AppData', 'Local');
    return path.join(base, 'tern', 'plugin-data', 'swarm-board', 'bindings.json');
  }
  const base = (process.env.XDG_DATA_HOME || '').trim() || path.join(os.homedir(), '.local', 'share');
  return path.join(base, 'tern', 'plugin-data', 'swarm-board', 'bindings.json');
}

function readStdinJson() {
  try {
    const raw = fs.readFileSync(0, 'utf8');
    const trimmed = (raw || '').trim();
    if (!trimmed) {
      return {};
    }
    const parsed = JSON.parse(trimmed);
    return isPlainObject(parsed) ? parsed : {};
  } catch {
    return {};
  }
}

function readBindings(filePath) {
  try {
    const raw = fs.readFileSync(filePath, 'utf8');
    const parsed = JSON.parse(raw);
    if (isPlainObject(parsed) && isPlainObject(parsed.panes)) {
      return { version: 1, panes: { ...parsed.panes } };
    }
  } catch {
    // Missing or corrupt bindings file starts fresh.
  }
  return { version: 1, panes: {} };
}

function resolveCwd(input) {
  const candidate = isNonEmptyString(input?.cwd)
    ? input.cwd
    : Array.isArray(input?.workspacePaths) && isNonEmptyString(input.workspacePaths[0])
      ? input.workspacePaths[0]
      : '';
  if (!isNonEmptyString(candidate)) {
    return '';
  }
  return path.resolve(expandHome(candidate.trim()));
}

function toFiniteNumber(value, fallback = 0) {
  const num = Number(value);
  return Number.isFinite(num) ? num : fallback;
}

function writeAtomic(filePath, payload) {
  const dir = path.dirname(filePath);
  fs.mkdirSync(dir, { recursive: true });
  const tmpPath = `${filePath}.${process.pid}.tmp`;
  try {
    fs.writeFileSync(tmpPath, `${JSON.stringify(payload, null, 2)}\n`, 'utf8');
    fs.renameSync(tmpPath, filePath);
  } catch (err) {
    try {
      if (fs.existsSync(tmpPath)) {
        fs.unlinkSync(tmpPath);
      }
    } catch {
      // Ignore cleanup failure.
    }
    throw err;
  }
}

function updateBindings(eventName, input) {
  const paneId = String(process.env.TERN_PANE ?? '').trim();
  if (!PANE_ID_RE.test(paneId)) {
    return;
  }

  const conversationId = (
    isNonEmptyString(input?.conversationId)
      ? input.conversationId
      : process.env.ANTIGRAVITY_CONVERSATION_ID || ''
  ).trim();
  if (!conversationId) {
    return;
  }

  const rootConversationId = (process.env.ANTIGRAVITY_ROOT_CONVERSATION_ID || '').trim();
  if (rootConversationId && rootConversationId !== conversationId) {
    return;
  }

  const bindingsPath = resolveBindingsPath();
  const data = readBindings(bindingsPath);
  const now = Date.now();
  const nextPanes = {};

  for (const [id, entry] of Object.entries(data.panes)) {
    if (!isPlainObject(entry)) {
      continue;
    }
    const updatedAt = toFiniteNumber(entry.updated_at_ms, NaN);
    if (!Number.isFinite(updatedAt) || now - updatedAt > STALE_MS) {
      continue;
    }
    nextPanes[id] = entry;
  }

  const prev = nextPanes[paneId];
  const sameConv = isPlainObject(prev) && prev.conversation_id === conversationId;
  let swarmActiveAtMs = sameConv ? toFiniteNumber(prev.swarm_active_at_ms, 0) : 0;
  let lastSwarmAction = sameConv && typeof prev.last_swarm_action === 'string' ? prev.last_swarm_action : '';
  const boardRequestSeq = sameConv ? toFiniteNumber(prev.board_request_seq, 0) : 0;

  let cwd = resolveCwd(input);
  if (!cwd && sameConv && typeof prev.cwd === 'string') {
    cwd = prev.cwd;
  }

  if (eventName === 'PreToolUse' && input?.toolCall?.name === 'swarm') {
    swarmActiveAtMs = now;
    const action = isNonEmptyString(input.toolCall?.args?.action)
      ? input.toolCall.args.action.trim()
      : 'swarm';
    lastSwarmAction = action;
  }

  nextPanes[paneId] = {
    conversation_id: conversationId,
    cwd,
    updated_at_ms: now,
    swarm_active_at_ms: swarmActiveAtMs,
    last_swarm_action: lastSwarmAction,
    board_request_seq: boardRequestSeq,
  };

  writeAtomic(bindingsPath, {
    version: 1,
    panes: nextPanes,
  });
}

function main() {
  const eventName = process.argv[2] || '';
  if (!EVENT_NAMES.has(eventName)) {
    emit({});
    return;
  }

  try {
    const input = readStdinJson();
    updateBindings(eventName, input);
  } catch {
    // Hook path must never block or fail the host.
  }

  emit(fallbackFor(eventName));
}

main();
