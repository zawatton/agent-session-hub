# agent-session-hub build and test entry points.
EMACS      ?= emacs
EAT_DIR    ?= $(subst \,/,$(HOME))/.emacs.d/external-packages/emacs-eat
# Directory with optional helpers (eat-windows-pty, my-claude-code-ide-broker).
LISP_DIR   ?= $(subst \,/,$(HOME))/.emacs.d/custom-lisp
SELECTOR   ?=
E2E        ?=

BATCH = $(EMACS) -Q --batch -L $(EAT_DIR) -L $(LISP_DIR) -L . -L test

.PHONY: compile test e2e clean

compile:
	rm -f agent-session-hub.elc
	$(BATCH) --eval '(setq byte-compile-error-on-warn t)' \
	  -f batch-byte-compile agent-session-hub.el
	rm -f agent-session-hub.elc

test:
	$(BATCH) $(foreach t,$(wildcard test/*-test.el),-l $(t)) \
	  --eval '(ert-run-tests-batch-and-exit $(if $(SELECTOR),"$(SELECTOR)",t))'

# Convenience wrapper.  The ledger calls test/run-e2e.sh directly because
# MSYS2 make drops the Windows environment that ssh and node need.
e2e:
	sh test/run-e2e.sh $(E2E)

clean:
	rm -f *.elc
