// Checks the stdin protocol of broker/broker.js against a real pty.
// Usage: node test/broker-test.js [path/to/broker.js]
//
// Copyright (C) 2026 zawatton
// SPDX-License-Identifier: GPL-3.0-or-later

'use strict';

const { spawn } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

const broker = path.resolve(process.argv[2] ||
                            path.join(__dirname, '..', 'broker', 'broker.js'));
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'ash-broker-'));
// Reports its size.  What it was sent is read from the broker's debug log:
// ConPTY repaints old output after a resize and does not pass on NUL.
const child = `
const size = () => process.stdout.columns + 'x' + process.stdout.rows;
process.stdin.setRawMode(true);
process.stdin.resume();
process.stdout.on('resize', () => console.log('[' + size() + ']'));
console.log('[' + size() + ']');
`;
const resize = (c, r) => `\0CCIH:RESIZE ${c} ${r}\n`;
const hex = (s) => Buffer.from(s, 'utf8').toString('hex');

// [name, chunks sent 150 ms apart, expected input, expected last size]
const cases = [
  ['alone', [resize(70, 20)], '', '70x20'],
  ['after input', ['abc' + resize(70, 20)], 'abc', '70x20'],
  ['between input', ['あ' + resize(70, 20) + 'い'], 'あい', '70x20'],
  ['two in a row', [resize(60, 18) + resize(70, 20)], '', '70x20'],
  ['split in the word', ['a\0CCIH:RE', 'SIZE 70 20\nb'], 'ab', '70x20'],
  ['split in the numbers', ['\0CCIH:RESIZE 7', '0 20\n'], '', '70x20'],
  ['lone NUL key', ['\0', 'x'], '\0x', '90x25'],
  ['NUL and other text', ['\0CCx'], '\0CCx', '90x25'],
];

function run([name, chunks, input, size], index) {
  return new Promise((resolve) => {
    const log = path.join(tmp, `${index}.log`);
    const p = spawn(process.execPath, [broker, '--cols', '90', '--rows', '25',
                                       '--', process.execPath, '-e', child],
                    { env: { ...process.env, CCIH_BROKER_DEBUG_LOG: log } });
    let out = '';
    let started = false;
    const finish = () => {
      const text = fs.existsSync(log) ? fs.readFileSync(log, 'utf8') : '';
      const got = [...text.matchAll(/\[>pty\] len=\d+ hex=([0-9a-f]*)/g)]
        .map((m) => m[1]).join('');
      const sizes = [...out.matchAll(/\[(\d+x\d+)\]/g)].map((m) => m[1]);
      const ok = got === hex(input) && sizes[sizes.length - 1] === size;
      console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}` +
                  (ok ? '' : `: input ${got}, sizes ${sizes}`));
      p.stdin.end();
      p.kill();
      resolve(ok);
    };
    const limit = setTimeout(finish, 20000);
    p.stdout.on('data', (d) => {
      out += d;
      if (started || !out.includes('[90x25]')) return;
      started = true;
      clearTimeout(limit);
      chunks.forEach((c, i) => setTimeout(() => p.stdin.write(c), 150 * i));
      setTimeout(finish, 150 * chunks.length + 1500);
    });
  });
}

Promise.all(cases.map(run)).then((results) => {
  fs.rmSync(tmp, { recursive: true, force: true });
  process.exitCode = results.every(Boolean) ? 0 : 1;
});
