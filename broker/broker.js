// agent-session-hub pty broker: runs a program inside a real Windows ConPTY
// (via @lydell/node-pty) and exposes it on plain stdin/stdout pipes.
//
// Copyright (C) 2026 zawatton
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Native Windows Emacs cannot create a pty.  It starts this script with
// `make-process' and pipes instead, and eat draws the output.
//
// Usage:
//   node broker.js [--cols N] [--rows N] [--cwd PATH] -- <command> [args...]
//
// Resize protocol:
//   A line `\x00CCIH:RESIZE <cols> <rows>\n' at the start of a chunk on stdin
//   resizes the pty and is not forwarded.  Every other byte goes to the
//   program unchanged.
//
// Debugging:
//   CCIH_BROKER_DEBUG_LOG=<path> appends all input and output to that file in
//   hex.  This includes everything typed, passwords too.

'use strict';

const pty = require('@lydell/node-pty');
const fs = require('fs');
const path = require('path');

// Debug log path: set CCIH_BROKER_DEBUG_LOG=<path> to enable
const DEBUG_LOG = process.env.CCIH_BROKER_DEBUG_LOG || '';
function dlog(tag, data) {
  if (!DEBUG_LOG) return;
  try {
    const ts = new Date().toISOString();
    const dump = Buffer.isBuffer(data) ? data.toString('hex')
                                       : Buffer.from(String(data), 'utf8').toString('hex');
    fs.appendFileSync(DEBUG_LOG, `${ts} [${tag}] len=${data.length || 0} hex=${dump}\n`);
  } catch (_) { /* ignore */ }
}

// ---------- argv parsing ----------

const argv = process.argv.slice(2);
let cols = 100;
let rows = 30;
let cwd = process.cwd();

let i = 0;
while (i < argv.length && argv[i] !== '--') {
  const a = argv[i];
  if (a === '--cols') {
    cols = parseInt(argv[++i], 10);
  } else if (a === '--rows') {
    rows = parseInt(argv[++i], 10);
  } else if (a === '--cwd') {
    cwd = argv[++i];
  } else {
    process.stderr.write(`broker: unknown option: ${a}\n`);
    process.exit(2);
  }
  i++;
}

if (argv[i] !== '--') {
  process.stderr.write(
    'broker: missing `--\' separator before command\n' +
    'usage: node broker.js [--cols N] [--rows N] [--cwd PATH] -- <cmd> [args...]\n'
  );
  process.exit(2);
}
i++;

const cmd = argv[i];
const cmdArgs = argv.slice(i + 1);

if (!cmd) {
  process.stderr.write('broker: missing command after `--\'\n');
  process.exit(2);
}

if (!Number.isFinite(cols) || cols <= 0) cols = 100;
if (!Number.isFinite(rows) || rows <= 0) rows = 30;

// ---------- spawn the child inside a real ConPTY ----------

let ptyProc;
try {
  // Note: @lydell/node-pty ignores `encoding: null' (unlike microsoft/node-pty)
  // and always emits strings via onData. process.stdout.write(string) re-encodes
  // as UTF-8, which is the right behavior for claude (UTF-8 throughout, terminal
  // escapes are pure ASCII). If a future child emits raw binary that needs
  // byte-perfect round-trip, switch to microsoft/node-pty + encoding: null.
  ptyProc = pty.spawn(cmd, cmdArgs, {
    name: 'xterm-256color',
    cols: cols,
    rows: rows,
    cwd: cwd,
    env: process.env,
    useConpty: true,
  });
} catch (err) {
  process.stderr.write(`broker: failed to spawn ${cmd}: ${err && err.message}\n`);
  process.exit(3);
}

// ---------- pipe child PTY output -> our stdout ----------

ptyProc.onData((data) => {
  // data is a string (see encoding note above). stdout.write encodes UTF-8.
  dlog('pty>', data);
  try {
    process.stdout.write(data);
  } catch (err) {
    // EPIPE etc. — parent went away. Kill the child and exit.
    try { ptyProc.kill(); } catch (_) {}
    process.exit(0);
  }
});

ptyProc.onExit(({ exitCode, signal }) => {
  // Best-effort flush, then exit with the child's exit code (or 0).
  const code = (typeof exitCode === 'number') ? exitCode : 0;
  if (process.stdout.writableLength === 0) {
    process.exit(code);
  } else {
    process.stdout.once('drain', () => process.exit(code));
    setTimeout(() => process.exit(code), 200);
  }
});

// ---------- pipe our stdin -> child PTY input (with resize control protocol) ----------

const RESIZE_MAGIC = Buffer.from([0x00, 0x43, 0x43, 0x49, 0x48, 0x3a, 0x52, 0x45, 0x53, 0x49, 0x5a, 0x45]);
// = "\x00CCIH:RESIZE"

process.stdin.on('data', (chunk) => {
  dlog('<stdin', chunk);
  let buf = chunk;

  // The broker may receive arbitrary chunk boundaries. We loop and pull off
  // any leading resize control messages, then forward the remainder.
  while (buf.length > 0) {
    if (buf.length >= RESIZE_MAGIC.length &&
        buf.slice(0, RESIZE_MAGIC.length).equals(RESIZE_MAGIC)) {
      const nlIdx = buf.indexOf(0x0a, RESIZE_MAGIC.length);
      if (nlIdx === -1) {
        // Incomplete control message; drop the partial. (Resize commands are
        // small and emitted intact; partial arrival is unlikely. Tolerating
        // it correctly would require an internal buffer.)
        return;
      }
      const argsStr = buf.slice(RESIZE_MAGIC.length, nlIdx).toString('ascii').trim();
      const parts = argsStr.split(/\s+/);
      const c = parseInt(parts[0], 10);
      const r = parseInt(parts[1], 10);
      if (Number.isFinite(c) && Number.isFinite(r) && c > 0 && r > 0) {
        try { ptyProc.resize(c, r); } catch (_) { /* ignore */ }
      }
      buf = buf.slice(nlIdx + 1);
      continue;
    }
    // No (more) control messages — forward the rest verbatim.
    dlog('>pty', buf);
    try { ptyProc.write(buf); } catch (_) { /* ignore */ }
    return;
  }
});

process.stdin.on('end', () => {
  try { ptyProc.kill(); } catch (_) {}
});

// ---------- error / signal handling ----------

process.on('SIGTERM', () => { try { ptyProc.kill(); } catch (_) {} });
process.on('SIGINT',  () => { try { ptyProc.kill(); } catch (_) {} });

process.on('uncaughtException', (err) => {
  process.stderr.write(`broker: uncaught: ${err && (err.stack || err.message)}\n`);
  try { ptyProc.kill(); } catch (_) {}
  process.exit(1);
});
