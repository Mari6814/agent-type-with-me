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

buffer_line_of() { bin/atm cat | grep -nF -- "$1" | head -1 | cut -d: -f1; }

wait_inserts() { # $1 = number of agent word ops to wait for
  local i count
  for i in $(seq 1 150); do
    count="$(grep -c $'\tinsert\t' "$STATE/events.log" 2>/dev/null || true)"
    if [ "${count:-0}" -ge "$1" ]; then
      return 0
    fi
    sleep 0.1
  done
  rec_die "agent did not type $1 words in time"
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
    -e HOME=/tmp/atm-home -e ATM_REPO=/workspace -e ATM_DIR=/state -e TERM=xterm-256color \
    "$IMAGE" sh -c "tmux -f /dev/null new-session -d -x $2 -y $3 'sh /workspace/demo/tmux_entry.sh /workspace/$1'; exec tail -f /dev/null" >/dev/null
  # frame capture runs INSIDE the container: pane text plus the human's
  # cursor position taken from the live protocol state, every FRAME_MS
  docker exec -d "$CONTAINER" sh -c 'i=0
while [ ! -f /workspace/tmp/rec-stop ]; do
  f="/workspace/tmp/rec-frames/f$(printf %04d $i).txt"
  tmux capture-pane -p -t 0 > "$f" 2>/dev/null
  cur=$(grep -o "\"cursor\":\[[0-9]*,[0-9]*\]" /state/state.json 2>/dev/null | head -n 1)
  cl=$(printf "%s" "$cur" | cut -d, -f1 | tr -dc "0-9")
  cc=$(printf "%s" "$cur" | cut -d, -f2 | tr -dc "0-9")
  printf "@@CURSOR %s %s\n" "${cl:-0}" "${cc:-0}" >> "$f"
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
  # a pleasant typing animation for the recording (the scripted agent can
  # then submit quickly; the plugin paces what the viewer sees)
  keys ':lua vim.g.agent_type_typing_ms = 25'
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
