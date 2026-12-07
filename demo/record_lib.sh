#!/usr/bin/env bash
# Shared machinery for the showcase recordings. Sourced by demo/record.sh
# and demo/record_interruption.sh, which set CONTAINER and STATE first.

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE="${ATM_NVIM_IMAGE:-agent-type-nvim:latest}"
FRAMES="$REPO/tmp/rec-frames"
export ATM_DIR="$STATE"

rec_die() {
  echo "recording failed: $*" >&2
  exit 1
}

keys() { docker exec "$CONTAINER" tmux send-keys -t 0 "$@"; }

type_slow() { # human-speed literal typing, one character at a time
  local text="$*" i
  for ((i = 0; i < ${#text}; i++)); do
    docker exec "$CONTAINER" tmux send-keys -t 0 -l "${text:i:1}"
    sleep 0.06
  done
}

caption() { # what the gif's caption bar says from now on ("you: …" / "agent: …")
  printf '%s' "$*" >"$REPO/tmp/rec-caption"
}

wait_change() { # $1 = text the human finished typing (an unhandled change holds it)
  local i
  for i in $(seq 1 300); do
    if bin/atm changes 2>/dev/null | grep -qF -- "$1"; then
      return 0
    fi
    sleep 0.1
  done
  rec_die "the change '$1' never showed up"
}

buffer_line_of() { bin/atm cat RECORDING.md | grep -nF -- "$1" | head -1 | cut -d: -f1; }

wait_writes() { # $1 = number of completed agent writes to wait for
  local i count
  for i in $(seq 1 300); do
    count="$(grep -c $'\tpush\t' "$STATE/events.log" 2>/dev/null || true)"
    if [ "${count:-0}" -ge "$1" ]; then
      return 0
    fi
    sleep 0.1
  done
  rec_die "agent did not complete $1 write(s) in time"
}

wait_file() { # $1 = file the scripted agent touches when a write starts
  local i
  for i in $(seq 1 300); do
    if [ -f "$1" ]; then
      return 0
    fi
    sleep 0.1
  done
  rec_die "agent did not start in time ($1)"
}

rec_start() { # $1=file to open, $2=tmux cols, $3=tmux rows
  cd "$REPO"
  docker image inspect "$IMAGE" >/dev/null 2>&1 || docker build -t "$IMAGE" "$REPO" >/dev/null
  rm -rf "$STATE" "$FRAMES" "$REPO/tmp/rec-stop"
  mkdir -p "$STATE" "$FRAMES"
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  docker run -d --name "$CONTAINER" \
    -v "$REPO:/workspace" -v "$STATE:/state" \
    -w /workspace -u "$(id -u):$(id -g)" \
    -e HOME=/tmp/atm-home -e ATM_REPO=/workspace -e ATM_HOST_REPO="$REPO" -e ATM_DIR=/state -e TERM=xterm-256color \
    "$IMAGE" sh -c "tmux -f /dev/null new-session -d -x $2 -y $3 'sh /workspace/demo/tmux_entry.sh /workspace/$1'; exec tail -f /dev/null" >/dev/null
  # frame capture runs INSIDE the container: pane text, both cursors as
  # nvim reports them, the caption, and a timestamp (demo/rec_capture.sh)
  rm -f "$REPO/tmp/rec-caption"
  docker exec -d "$CONTAINER" sh /workspace/demo/rec_capture.sh
  local i
  for i in $(seq 1 100); do
    if docker exec "$CONTAINER" tmux capture-pane -p -t 0 2>/dev/null | grep -q "Project notes"; then
      return 0
    fi
    sleep 0.1
  done
  rec_die "nvim TUI did not come up"
}

rec_session() {
  # slow enough to follow every character the agent types
  keys ':lua vim.g.agent_type_typing_ms = 70; vim.g.agent_type_typing_cap_ms = 20000'
  keys Enter
  keys ':AgentType'
  keys Enter
  local i
  for i in $(seq 1 100); do
    if bin/atm status >/dev/null 2>&1; then
      sleep 0.3
      keys Escape # dismiss the start message's "Press ENTER" prompt
      return 0
    fi
    sleep 0.1
  done
  rec_die "session did not come up"
}

rec_finish() { # $1 = output gif path
  sleep 0.8
  touch "$REPO/tmp/rec-stop"
  sleep 0.8
  docker rm -f "$CONTAINER" >/dev/null 2>&1
  docker run --rm -e RUN_UID="$(id -u)" -e RUN_GID="$(id -g)" \
    -v "$REPO:/ws" -w /ws alpine:3.20 sh -c \
    'apk add -q py3-pillow font-dejavu su-exec >/dev/null 2>&1; exec su-exec "$RUN_UID:$RUN_GID" python3 demo/render_gif.py tmp/rec-frames '"$1"
}
