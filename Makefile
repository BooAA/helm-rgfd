# Makefile for helm-rgfd.
#
# EMACS must be an Emacs that does not load your own init files; all
# targets run it with -Q and a throwaway HOME.  HELM_LOAD_PATH is a
# colon separated list of directories containing helm, helm-core and
# their dependencies (async, wfnames).

EMACS ?= emacs
HELM_LOAD_PATH ?=
TREE ?= /tmp/helm-rgfd-tree
PYTHON ?= python3

TMPHOME := $(shell mktemp -d -u /tmp/helm-rgfd-home.XXXXXX)
LOADPATH_ARGS := $(foreach d,$(subst :, ,$(HELM_LOAD_PATH)),-L $(d))
BATCH = HOME=$(TMPHOME) $(EMACS) -Q --batch -L . $(LOADPATH_ARGS)

.PHONY: all compile checkdoc unit fuzz test test-interactive bench tree clean

all: test

compile:
	@trap 'rm -rf "$(TMPHOME)"' EXIT; mkdir -p "$(TMPHOME)"; \
	$(BATCH) --eval '(setq byte-compile-error-on-warn t)' \
	  -f batch-byte-compile helm-rgfd.el

checkdoc:
	@trap 'rm -rf "$(TMPHOME)"' EXIT; mkdir -p "$(TMPHOME)"; \
	$(BATCH) -l test/checkdoc-batch.el helm-rgfd.el

unit: compile
	@trap 'rm -rf "$(TMPHOME)"' EXIT; mkdir -p "$(TMPHOME)"; \
	$(BATCH) -l ert -l test/helm-rgfd-test.el -f ert-run-tests-batch-and-exit

fuzz: compile
	@trap 'rm -rf "$(TMPHOME)"' EXIT; mkdir -p "$(TMPHOME)"; \
	$(BATCH) -l test/fuzz-batch.el --eval '(helm-rgfd-fuzz-run 1000 42)'

test: compile checkdoc unit

tree:
	test -d $(TREE) || $(PYTHON) test/make-tree.py $(TREE) 220000

test-interactive: compile
	RGFD_EMACS=$(EMACS) RGFD_LOADPATH=$(HELM_LOAD_PATH) \
	  $(PYTHON) test/harness/interactive_test.py

bench: compile tree
	RGFD_EMACS=$(EMACS) RGFD_LOADPATH=$(HELM_LOAD_PATH) \
	  $(PYTHON) test/harness/bench.py --root $(TREE)

clean:
	rm -f *.elc test/*.elc
