#!/bin/sh
# Run one agent-session-hub E2E scenario in batch Emacs.
# Usage: [ASH_TEST_HOST=user@host] test/run-e2e.sh SCENARIO
# SCENARIO names a function ash-e2e-SCENARIO defined in any test/*-e2e.el.
# Remote scenarios need ASH_TEST_HOST; local ones do not.
# Invoked directly rather than through make: MSYS2 make drops the Windows
# environment that ssh and node need.
case "$1" in ""|*[!a-z0-9-]*) echo "usage: $0 SCENARIO" >&2; exit 2;; esac
root=$(cd "$(dirname "$0")/.." && pwd)
emacs_d="${ASH_EMACS_D:-$HOME/.emacs.d}"
eat_dir="${EAT_DIR:-$emacs_d/external-packages/emacs-eat}"
lisp_dir="${LISP_DIR:-$emacs_d/custom-lisp}"
broker="${ASH_BROKER_PATH:-$lisp_dir/ccih-pty-broker/broker.js}"
command -v cygpath >/dev/null 2>&1 && broker=$(cygpath -m "$broker")
cd "$root" || exit 1
ASH_BROKER_PATH="$broker" exec "${EMACS:-emacs}" -Q --batch \
  -L "$eat_dir" -L "$lisp_dir" -L . -L test \
  $(for f in test/*-e2e.el; do printf -- "-l %s " "$f"; done) --eval "(ash-e2e-run '$1)"
