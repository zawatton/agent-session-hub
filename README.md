# agent-session-hub

Run long-lived terminal agents (Claude Code, Codex, or any command-line
program) in [eat](https://codeberg.org/akib/emacs-eat) buffers, and get all of
them back after Emacs or the computer restarts.

- **Remote sessions** live in tmux on a host you reach over ssh, so they keep
  running while Emacs is away. The hub reattaches to them.
- **Local agents** end with Emacs. The hub records the directory, agent and
  session id of each one, and starts it again with the agent's own resume
  command.

The package is young and used daily by its author on native Windows Emacs.
Expect rough edges elsewhere.

## Features

- Open or restore every tmux session of every configured host, with retries
  while the network comes up and reattachment when ssh drops.
- Detect whether an agent is working, waiting for input or idle; show an
  overview, a mode-line count and a notification.
- One tab-bar tab per session, grouped by host.
- Names for sessions that survive a restore.
- Display fixes on top of eat: wide (CJK) characters around erases, line wraps
  and resizes; recovery after a terminal error; repaint rows that did not
  change are skipped, so busy sessions in the background cost little.

## Requirements

- Emacs 29.1 or later and eat 0.9 or later. Development currently happens on
  Emacs 31.1.
- For remote sessions: ssh with key login (listing sessions cannot ask for a
  password) and tmux on the host. The default settings need tmux 3.2 or later;
  set `agent-session-hub-tmux-client-features` to `nil` for older versions.
- On Windows: Node.js 18 or later, see below.

### Windows pty broker

Native Windows Emacs has no pty, so the hub starts programs through a small
Node.js script, `broker/broker.js`, built on
[@lydell/node-pty](https://github.com/lydell/node-pty). Install its dependency
once after cloning:

```sh
cd agent-session-hub/broker
npm ci
```

To use another script, set `agent-session-hub-broker-path`. The header of
`broker/broker.js` describes the arguments and the resize protocol.

For debugging, the environment variable `CCIH_BROKER_DEBUG_LOG` names a file
that receives all terminal input and output, including anything you type such as
passwords. It is off by default.

Other systems use eat's own pty support and need no broker.

## Installation

```sh
git clone https://github.com/zawatton/agent-session-hub
```

```elisp
(add-to-list 'load-path "/path/to/agent-session-hub")
(require 'agent-session-hub)
(require 'agent-session-hub-local)
(require 'agent-session-hub-overview)   ; also loads state detection
(require 'agent-session-hub-tabs)

(setq agent-session-hub-hosts '(("server" . "user@host.example")))

;; Optional
(agent-session-hub-tabs-mode 1)
(agent-session-hub-state-mode-line-mode 1)
(add-hook 'emacs-startup-hook #'agent-session-hub-restore-all)
```

If programs on a host do not know eat's terminal type, run
`M-x agent-session-hub-install-terminfo` once for that host (it needs `tic`
there).

Compiled files are noticeably faster. Build them with
`make elc EAT_DIR=/path/to/eat`, again after every update. With
`load-prefer-newer` set to `t`, Emacs never loads an outdated compiled file.

## Commands

| Command | Purpose |
|---|---|
| `agent-session-hub-open` | Open a tmux session |
| `agent-session-hub-restore-all` | Open every remote session and relaunch recorded local agents |
| `agent-session-hub-local-start` | Start and record an agent in a local directory |
| `agent-session-hub-local-restore` | Relaunch recorded local agents only |
| `agent-session-hub-overview` | List remote sessions with their state; `RET` opens one, `g` polls again |
| `agent-session-hub-rename` | Name the session in this buffer |
| `agent-session-hub-state-start-polling`, `-stop-polling` | Control state polling |

Keys in session buffers:

| Key | Action |
|---|---|
| `C-c C-r` | Rename the session |
| `C-c ESC` | Send Escape to the agent (useful with evil) |
| `mouse-1` | Move the input cursor to the click |

All options are in `M-x customize-group RET agent-session-hub`. Support for
more agents can be added with `agent-session-hub-local-register-profile` and
`agent-session-hub-state-register-profile`.

## Known limits

- A local agent is restored by the session id recorded for its buffer. If you
  switch to another conversation inside the agent, the recorded one comes back.
- Some output that uses a scroll region smaller than the screen is still drawn
  wrongly by eat.
- The package uses internal functions of eat, so a new eat version can break it.

## Development

```sh
make compile EAT_DIR=/path/to/eat   # byte-compile with warnings as errors
make test EAT_DIR=/path/to/eat      # unit tests, no network needed
node test/broker-test.js            # Windows broker, after npm ci in broker/
ASH_TEST_HOST=user@host sh test/run-e2e.sh open   # end-to-end, needs a host
```

`make compile` deletes the compiled files; run `make elc` afterwards.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
