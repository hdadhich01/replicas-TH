SHELL := /bin/bash

PREFIX ?= $(HOME)/.local
BIN     = $(PREFIX)/bin

.PHONY: install uninstall test lint clean demo demo-multi help

help:
	@awk 'BEGIN{FS=":.*##"} /^[a-z-]+:.*##/{printf "  %-14s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

install: ## symlink the `memory` CLI into $(BIN)
	./install.sh

uninstall: ## remove installed symlink
	rm -f $(BIN)/memory

test: ## run the test suite
	./tests/test.sh

lint: ## shellcheck the sources (no-op if shellcheck is missing)
	@if command -v shellcheck >/dev/null; then \
	    shellcheck -x memory lib/*.sh install.sh tests/test.sh; \
	  else \
	    echo "shellcheck not installed (skipping)"; \
	  fi

clean: ## remove scratch vaults
	rm -rf .tmp-vault .multi-vault

demo: ## single-agent walkthrough
	@MEMORY_VAULT=$$PWD/.tmp-vault MEMORY_AGENT_ID=demo bash -c '\
	  rm -rf $$MEMORY_VAULT; ./memory init; \
	  ./memory write "Chose PostgreSQL for JSONB" --tags decision,db --scope shared --confidence 0.9; \
	  ./memory write "Auth uses JWTs with 1h expiry" --tags auth,decision --scope shared --confidence 0.8; \
	  ./memory write "Local scratchpad: trying to repro bug #42"; \
	  echo; ./memory status; \
	  echo; ./memory search auth; \
	  echo; ./memory dream scan'

demo-multi: ## two agents writing concurrently into the same vault
	@MEMORY_VAULT=$$PWD/.multi-vault bash -c '\
	  rm -rf $$MEMORY_VAULT; \
	  MEMORY_AGENT_ID=alpha ./memory init >/dev/null; \
	  for i in 1 2 3; do \
	    ( MEMORY_AGENT_ID=alpha ./memory write "alpha finding $$i" --tags demo,alpha >/dev/null ) & \
	    ( MEMORY_AGENT_ID=beta  ./memory write "beta finding $$i"  --tags demo,beta  >/dev/null ) & \
	  done; wait; \
	  echo "=== status (two agents, 6 concurrent writes) ==="; \
	  MEMORY_AGENT_ID=alpha ./memory status; \
	  echo; \
	  echo "=== alpha queries the vault for beta-tagged entries ==="; \
	  MEMORY_AGENT_ID=alpha ./memory search beta'
