# Archetype: custom — runnable/command with a gate-only build.
# Products are source, not binaries: a nvim plugin (nvim-plugin/), an agent
# CLI + MCP server (bin/, python/), and a docker sandbox image (Dockerfile).
# The agent tools are optionally linked onto PATH by `make install`; runtime
# state lives under the XDG state dir (or $ATM_DIR).
# Default: build — format + lint + test, then you are ready to collaborate.

SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
.DELETE_ON_ERROR:

.DEFAULT_GOAL := build

REPO := $(CURDIR)
IMAGE := agent-type-nvim:latest
LUA_IMAGE := alpine:3.20
PY_IMAGE := ghcr.io/astral-sh/uv:python3.12-bookworm-slim
LUA_FILES := $(shell find nvim-plugin sandbox -name '*.lua')
PY_FILES := python/atm_core.py bin/atm bin/atm-mcp demo/record_agent.py demo/render_gif.py
PREFIX ?= $(HOME)/.local
BINDIR := $(PREFIX)/bin
LUA_TOOLRUN := docker run --rm -e RUN_UID="$(shell id -u)" -e RUN_GID="$(shell id -g)" \
	-v "$(REPO):/ws" -w /ws $(LUA_IMAGE) \
	sh -c 'apk add -q luacheck stylua su-exec >/dev/null 2>&1; exec su-exec "$$RUN_UID:$$RUN_GID" "$$@"' sh
PY_TOOLRUN := docker run --rm -u "$(shell id -u):$(shell id -g)" -e HOME=/tmp \
	-e RUFF_CACHE_DIR=/tmp/ruff-cache \
	-v "$(REPO):/ws" -w /ws $(PY_IMAGE) \
	sh -c 'exec uvx --quiet ruff "$$@"' sh

.PHONY: build format lint test check image run demo record record-interrupt clean help install uninstall

build: format lint test
	@echo "build: gates passed — plugin, CLI and MCP server are ready"

format:
	$(LUA_TOOLRUN) stylua nvim-plugin sandbox
	$(PY_TOOLRUN) format $(PY_FILES) tests

lint:
	$(LUA_TOOLRUN) luacheck nvim-plugin sandbox
	$(PY_TOOLRUN) check $(PY_FILES) tests

test:
	python3 -m unittest discover -s tests/unit
	./tests/integration/run_tests.sh

# read-only gate: identical to build but never rewrites files
check:
	$(LUA_TOOLRUN) stylua --check nvim-plugin sandbox
	$(LUA_TOOLRUN) luacheck nvim-plugin sandbox
	$(PY_TOOLRUN) format --check $(PY_FILES) tests
	$(PY_TOOLRUN) check $(PY_FILES) tests
	python3 -m unittest discover -s tests/unit
	./tests/integration/run_tests.sh

image:
	docker build -t $(IMAGE) $(REPO)

# start the interactive nvim sandbox and enable collaboration on demo/README.md
run: build image
	@echo ""
	@echo "=== agent side (from this repo, in another window) ==="
	@echo "  bin/atm status && bin/atm cat        # see what the human sees"
	@echo "  bin/atm type \"hello \$$AGENT_NAME\"    # type word-sized ops"
	@echo "  bin/atm watch                        # block until the human types"
	@echo ""
	@bin/nvim-docker nvim demo/README.md -c 'AgentTypeStart review'

# visual demo: nvim TUI in tmux, fake agent typing live, screen captured
demo: image
	./demo/tmux_demo.sh

# re-record the showcase GIF for the README (docker nvim + scripted agent)
record: image
	./demo/record.sh

# re-record the interruption close-up GIF (maintainer-facing)
record-interrupt: image
	./demo/record_interruption.sh

clean:
	rm -rf "$(REPO)/tmp" "$(REPO)/tests/integration/artifacts"

# link the agent-side tools onto your PATH (~/.local/bin by default).
# they resolve their own repo location, so the links stay valid.
install: build
	mkdir -p "$(BINDIR)"
	ln -sfn "$(REPO)/bin/atm" "$(BINDIR)/atm"
	ln -sfn "$(REPO)/bin/atm-mcp" "$(BINDIR)/atm-mcp"
	@echo "installed $(BINDIR)/atm -> $(REPO)/bin/atm"
	@echo "installed $(BINDIR)/atm-mcp -> $(REPO)/bin/atm-mcp"
	@echo "agents now just run: atm status | atm watch"

uninstall:
	@for f in atm atm-mcp; do \
	  target="$(REPO)/bin/$$f"; \
	  if [ -L "$(BINDIR)/$$f" ] && [ "$$(readlink "$(BINDIR)/$$f")" = "$$target" ]; then \
	    rm -f "$(BINDIR)/$$f"; echo "removed $(BINDIR)/$$f"; \
	  else \
	    echo "skipped $(BINDIR)/$$f (not installed by this repo)"; \
	  fi; \
	done

help:
	@echo "Default action: build (format + lint + test)"
	@echo ""
	@echo "  build   format, lint, run unit + integration tests"
	@echo "  check   read-only gate (no file rewrites) — what CI runs"
	@echo "  format  stylua + ruff format, rewrites files (docker, no host tools)"
	@echo "  lint    luacheck + ruff check"
	@echo "  test    unit (host python) + integration (docker nvim + fake agent)"
	@echo "  image   build the agent-type-nvim docker sandbox image"
	@echo "  run     start the interactive nvim sandbox on demo/README.md (gates first)"
	@echo "  demo    scripted visual demo: agent types into the TUI, screen captured"
	@echo "  record  re-record the README showcase GIF (docker nvim + scripted agent)"
	@echo "  record-interrupt  re-record the interruption close-up GIF"
	@echo "  clean   remove tmp/ and test artifacts (repo-local only)"
	@echo "  install link atm + atm-mcp onto PATH (PREFIX=$(PREFIX), default ~/.local)"
	@echo "  uninstall remove only what install placed"
	@echo "  help    this listing"
