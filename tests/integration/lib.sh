#!/usr/bin/env bash
# Shared helpers for the integration tests (bash, Linux & macOS compatible).
#
# The nvim side runs in the docker sandbox; the agent side (atm CLI, fake
# agent) runs on the host and shares the session dir through the mount that
# sandbox/nvim-docker sets up ($ATM_DIR <-> /state).

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
STATE="$REPO/tmp/state"
export ATM_DIR="$STATE"
SOCK="/state/nvim.sock" # path INSIDE the container (= the mounted $STATE)

PASS=0
FAIL=0
ALL_CONTAINERS=()
NVIM_JOB=""

say() { printf '%s\n' "$*"; }
pass() { PASS=$((PASS + 1)); say "PASS: $1"; }
fail_test() { FAIL=$((FAIL + 1)); say "FAIL: $1"; }

assert_eq() { # desc expected actual
  if [ "$2" = "$3" ]; then
    pass "$1"
  else
    fail_test "$1 — expected [$2] got [$3]"
  fi
}

assert_contains() { # desc needle haystack
  case "$3" in
  *"$2"*) pass "$1" ;;
  *) fail_test "$1 — [$2] not found in [$3]" ;;
  esac
}

assert_not_contains() { # desc needle haystack
  case "$3" in
  *"$2"*) fail_test "$1 — [$2] unexpectedly found" ;;
  *) pass "$1" ;;
  esac
}

jget() { # extract one top-level field from JSON on stdin
  python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get(sys.argv[1]))' "$1"
}

atm() { "$REPO/bin/atm" "$@"; }

start_nvim() { # $1=container, $2=file, rest: extra nvim args
  local name="$1"
  shift
  local file="$1"
  shift
  rm -rf "$STATE"
  mkdir -p "$STATE"
  ALL_CONTAINERS+=("$name")
  # these scenarios predate consume turns: run them relaxed; a strict test
  # can override with --cmd 'let g:agent_type_require_turn = 1'
  ATM_CONTAINER="$name" "$REPO/sandbox/nvim-docker" nvim --headless "$file" \
    --cmd 'let g:agent_type_require_turn = 0' \
    --listen "$SOCK" "$@" >/dev/null 2>&1 &
  NVIM_JOB=$!
  local i
  for i in $(seq 1 150); do
    if atm status >/dev/null 2>&1; then
      pass "session up ($name)"
      return 0
    fi
    sleep 0.1
  done
  fail_test "nvim session did not come up ($name)"
  return 1
}

remote() { # $1=container, $2=keys  — fake the human's keystrokes
  docker exec -u "$(id -u):$(id -g)" -e HOME=/tmp/atm-home "$1" \
    nvim --server "$SOCK" --remote-send "$2"
}

stop_nvim() { # $1=container
  remote "$1" ':qa!<CR>' >/dev/null 2>&1 || true
  if [ -n "$NVIM_JOB" ]; then
    wait "$NVIM_JOB" 2>/dev/null || true
    NVIM_JOB=""
  fi
  docker rm -f "$1" >/dev/null 2>&1 || true
}

wait_for() { # $1=desc, $2=ticks(×0.1s), $3=command...
  local desc="$1" n="$2"
  shift 2
  local i
  for i in $(seq 1 "$n"); do
    if "$@" >/dev/null 2>&1; then
      pass "wait: $desc"
      return 0
    fi
    sleep 0.1
  done
  fail_test "wait: $desc (timeout)"
  return 1
}

cleanup_containers() {
  local c
  if [ -n "$NVIM_JOB" ]; then
    kill "$NVIM_JOB" 2>/dev/null || true
    NVIM_JOB=""
  fi
  for c in "${ALL_CONTAINERS[@]}"; do
    docker rm -f "$c" >/dev/null 2>&1 || true
  done
}
