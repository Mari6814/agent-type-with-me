# Archetype: custom — runnable/command with a gate-only build.
# Products are source, not binaries: a nvim plugin (lua/, plugin/), one agent
# CLI (bin/atm, which also serves MCP via `atm mcp`; logic in python/), and a
# docker sandbox image (Dockerfile). The plugin is installed with lazy.nvim,
# which also puts bin/atm on PATH (see README.md); live sessions live under
# ${TMPDIR:-/tmp}/type-with-me/ (or $ATM_DIR).
# Default: build — format + lint + test, then you are ready to collaborate.

SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
.DELETE_ON_ERROR:

.DEFAULT_GOAL := build

REPO := $(CURDIR)
IMAGE := agent-type-nvim:latest
LUA_IMAGE := alpine:3.20
PY_IMAGE := ghcr.io/astral-sh/uv:python3.12-bookworm-slim
LUA_FILES := $(shell find lua plugin sandbox -name '*.lua')
PY_FILES := python/atm_core.py python/atm_mcp.py bin/atm demo/record_agent.py demo/render_gif.py
LUA_TOOLRUN := docker run --rm -e RUN_UID="$(shell id -u)" -e RUN_GID="$(shell id -g)" \
	-v "$(REPO):/ws" -w /ws $(LUA_IMAGE) \
	sh -c 'apk add -q luacheck stylua su-exec >/dev/null 2>&1; exec su-exec "$$RUN_UID:$$RUN_GID" "$$@"' sh
PY_TOOLRUN := docker run --rm -u "$(shell id -u):$(shell id -g)" -e HOME=/tmp \
	-e RUFF_CACHE_DIR=/tmp/ruff-cache \
	-v "$(REPO):/ws" -w /ws $(PY_IMAGE) \
	sh -c 'exec uvx --quiet ruff "$$@"' sh

.PHONY: build format lint test check image run demo record record-interrupt clean help

build: format lint test
	@echo "build: gates passed — plugin, CLI and MCP server are ready"

format:
	$(LUA_TOOLRUN) stylua lua plugin sandbox
	$(PY_TOOLRUN) format $(PY_FILES) tests

lint:
	$(LUA_TOOLRUN) luacheck lua plugin sandbox
	$(PY_TOOLRUN) check $(PY_FILES) tests

test:
	python3 -m unittest discover -s tests/unit
	./tests/integration/run_tests.sh

# read-only gate: identical to build but never rewrites files
check:
	$(LUA_TOOLRUN) stylua --check lua plugin sandbox
	$(LUA_TOOLRUN) luacheck lua plugin sandbox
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
	@echo "  bin/atm claim --expect \"Hello from the human.\"   # -> claim id, then:"
	@echo "  bin/atm push --claim <id> --expect \"Hello from the human.\" --text \"Hello from the agent.\""
	@echo "  bin/atm wait                          # block until the human edits, asks or stops"
	@echo ""
	@sandbox/nvim-docker nvim demo/README.md -c 'AgentType'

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

help:
	@echo "Default action: build (format + lint + test)"
	@echo ""
	@echo "  build   format, lint, run unit + integration tests"
	@echo "  check   read-only gate (no file rewrites) — what CI runs"
	@echo "  format  stylua + ruff format, rewrites files (docker, no host tools)"
	@echo "  lint    luacheck + ruff check"
	@echo "  test    unit (host python) + integration (docker nvim + the real atm CLI)"
	@echo "  image   build the agent-type-nvim docker sandbox image"
	@echo "  run     start the interactive nvim sandbox on demo/README.md (gates first)"
	@echo "  demo    scripted visual demo: agent writes into the TUI, screen captured"
	@echo "  record  re-record the README showcase GIF (docker nvim + scripted agent)"
	@echo "  record-interrupt  re-record the interruption close-up GIF"
	@echo "  clean   remove tmp/ and test artifacts (repo-local only)"
	@echo "  help    this listing"
