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
//   A line `\x00CCIH:RESIZE <cols> <rows>\n' on stdin resizes the pty and is
//   not forwarded.  Every other byte goes to the program unchanged.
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

// The message may share a chunk with other input or be split over chunks.
const RESIZE_WORD = '\x00CCIH:RESIZE ';
const RESIZE_LINE = /\x00CCIH:RESIZE +(\d{1,5}) +(\d{1,5})\r?\n/;
const RESIZE_PARTIAL = /^\x00CCIH:RESIZE [\d \r]{0,16}$/;

let held = Buffer.alloc(0);     // possible start of a resize message
let heldTimer = null;

function forward(buf) {
  if (buf.length === 0) return;
  dlog('>pty', buf);
  try { ptyProc.write(buf); } catch (_) { /* ignore */ }
}

// Index where an unfinished resize message starts at the end of TEXT, or -1.
function partialStart(text) {
  const at = text.lastIndexOf('\x00');
  if (at === -1) return -1;
  const tail = text.slice(at);
  return RESIZE_WORD.startsWith(tail) || RESIZE_PARTIAL.test(tail) ? at : -1;
}

process.stdin.on('data', (chunk) => {
  dlog('<stdin', chunk);
  clearTimeout(heldTimer);
  let buf = Buffer.concat([held, chunk]);
  held = Buffer.alloc(0);

  // latin1 keeps one character per byte, so indexes fit the buffer.
  let m;
  while ((m = RESIZE_LINE.exec(buf.toString('latin1')))) {
    forward(buf.subarray(0, m.index));
    const c = parseInt(m[1], 10);
    const r = parseInt(m[2], 10);
    if (c > 0 && r > 0) {
      try { ptyProc.resize(c, r); } catch (_) { /* ignore */ }
    }
    buf = buf.subarray(m.index + m[0].length);
  }

  const at = partialStart(buf.toString('latin1'));
  if (at === -1) {
    forward(buf);
    return;
  }
  forward(buf.subarray(0, at));
  held = buf.subarray(at);
  // A lone NUL is most likely the C-@ key, so it must not wait long.
  heldTimer = setTimeout(() => {
    const rest = held;
    held = Buffer.alloc(0);
    forward(rest);
  }, held.length === 1 ? 50 : 1000);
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
