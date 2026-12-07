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

type_chunks() { # paced literal typing so the gif shows keystrokes landing
  local chunk
  for chunk in "$@"; do
    docker exec "$CONTAINER" tmux send-keys -t 0 -l "$chunk"
    sleep 0.14
  done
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
  # frame capture runs INSIDE the container: pane text plus the human's
  # cursor position taken from the live protocol state, every FRAME_MS
  docker exec -d "$CONTAINER" sh -c 'i=0
while [ ! -f /workspace/tmp/rec-stop ]; do
  f="/workspace/tmp/rec-frames/f$(printf %04d $i).txt"
  tmux capture-pane -p -t 0 > "$f" 2>/dev/null
  cur=$(tmux display-message -p -t 0 "#{cursor_y} #{cursor_x}" 2>/dev/null)
  cl=$(printf "%s" "$cur" | cut -d" " -f1 | tr -dc "0-9")
  cc=$(printf "%s" "$cur" | cut -d" " -f2 | tr -dc "0-9")
  cl=${cl:-0}
  cc=${cc:-0}
  gutter=$(awk "{ match(\$0, /^ *[0-9]+ /); print RLENGTH }" "$f" 2>/dev/null)
  gutter=${gutter:-0}
  [ "$cc" -gt "$gutter" ] && cc=$((cc - gutter)) || cc=0
  printf "@@CURSOR %s %s\n" "$((cl + 1))" "$cc" >> "$f"
  i=$((i + 1))
  sleep '"${FRAME_MS:-0.35}"'
done'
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
  # a pleasant typing animation for the recording: 25 ms per character, and
  # a generous cap so a whole paragraph is seen being typed
  keys ':lua vim.g.agent_type_typing_ms = 25; vim.g.agent_type_typing_cap_ms = 6000'
  keys Enter
  keys ':AgentTypeStart auto'
  keys Enter
  local i
  for i in $(seq 1 100); do
    if bin/atm status >/dev/null 2>&1; then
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
