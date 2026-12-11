#!/bin/sh
# Run one agent-session-hub E2E scenario in batch Emacs.
# Usage: ASH_TEST_HOST=user@host test/run-e2e.sh resize|open|restore
# Invoked directly rather than through make: MSYS2 make drops the Windows
# environment that ssh and node need.
case "$1" in resize|open|restore) ;; *) echo "usage: $0 resize|open|restore" >&2; exit 2;; esac
[ -n "$ASH_TEST_HOST" ] || { echo "ASH_TEST_HOST is not set" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
emacs_d="${ASH_EMACS_D:-$HOME/.emacs.d}"
eat_dir="${EAT_DIR:-$emacs_d/external-packages/emacs-eat}"
lisp_dir="${LISP_DIR:-$emacs_d/custom-lisp}"
broker="${ASH_BROKER_PATH:-$lisp_dir/ccih-pty-broker/broker.js}"
command -v cygpath >/dev/null 2>&1 && broker=$(cygpath -m "$broker")
cd "$root" || exit 1
ASH_BROKER_PATH="$broker" exec "${EMACS:-emacs}" -Q --batch \
  -L "$eat_dir" -L "$lisp_dir" -L . -L test \
  -l test/agent-session-hub-e2e.el --eval "(ash-e2e-run '$1)"
