# agent-session-hub build and test entry points.
EMACS      ?= emacs
EAT_DIR    ?= $(subst \,/,$(HOME))/.emacs.d/external-packages/emacs-eat
# Directory with optional helpers (eat-windows-pty, my-claude-code-ide-broker).
LISP_DIR   ?= $(subst \,/,$(HOME))/.emacs.d/custom-lisp
SELECTOR   ?=
E2E        ?=

BATCH = $(EMACS) -Q --batch -L $(EAT_DIR) -L $(LISP_DIR) -L . -L test

.PHONY: compile elc test test-broker e2e clean

compile:
	rm -f *.elc
	$(BATCH) --eval '(setq byte-compile-error-on-warn t)' \
	  -f batch-byte-compile $(wildcard agent-session-hub*.el)
	rm -f *.elc

# Compiled files for daily use.  Emacs loads them while they are newer than
# the sources (load-prefer-newer), so run this again after a change.
elc:
	$(BATCH) -f batch-byte-compile $(wildcard agent-session-hub*.el)

test:
	$(BATCH) $(foreach t,$(wildcard test/*-test.el),-l $(t)) \
	  --eval '(ert-run-tests-batch-and-exit $(if $(SELECTOR),"$(SELECTOR)",t))'

# Windows only; needs `npm ci' in broker/ first.
test-broker:
	node test/broker-test.js

# Convenience wrapper.  The ledger calls test/run-e2e.sh directly because
# MSYS2 make drops the Windows environment that ssh and node need.
e2e:
	sh test/run-e2e.sh $(E2E)

clean:
	rm -f *.elc
