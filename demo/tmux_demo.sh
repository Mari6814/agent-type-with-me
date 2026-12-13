#!/usr/bin/env bash
# Visual demo: the real nvim TUI runs inside tmux in the sandbox container,
# the agent (host side, bin/atm) writes into it through the protocol, and
# tmux capture-pane records what the human actually sees on screen.
#
# The buffer is never saved to disk: this demonstrates agent interaction
# with the LIVE BUFFER, not the file.
set -uo pipefail

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

IMAGE="${ATM_NVIM_IMAGE:-agent-type-nvim:latest}"
CONTAINER=atm-demo
STATE="$REPO/tmp/demo-state"
export ATM_DIR="$STATE"

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  docker build -t "$IMAGE" "$REPO" >/dev/null
fi

rm -rf "$STATE"
mkdir -p "$STATE"
docker rm -f "$CONTAINER" >/dev/null 2>&1 || true

cleanup() {
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "== starting the nvim sandbox (tmux inside the container) =="
docker run -d --name "$CONTAINER" \
  -v "$REPO:/workspace" \
  -v "$STATE:/state" \
  -w /workspace \
  -u "$(id -u):$(id -g)" \
  -e HOME=/tmp/atm-home \
  -e ATM_REPO=/workspace \
  -e ATM_HOST_REPO="$REPO" \
  -e ATM_DIR=/state \
  -e TERM=xterm-256color \
  "$IMAGE" sh -c 'tmux -f /dev/null new-session -d -x 110 -y 30 "sh /workspace/demo/tmux_entry.sh"; exec tail -f /dev/null' >/dev/null

die_no_session() {
  echo "demo failed: no active session in $STATE after 10s" >&2
  exit 1
}

# 1) wait until the nvim TUI is up, 2) enable the session, 3) wait for state
for _ in $(seq 1 100); do
  if docker exec "$CONTAINER" tmux capture-pane -p -t 0 2>/dev/null | grep -q "demo document"; then
    break
  fi
  sleep 0.1
done
docker exec "$CONTAINER" tmux send-keys -t 0 ':AgentType' Enter
for _ in $(seq 1 100); do
  if bin/atm status >/dev/null 2>&1; then break; fi
  sleep 0.1
done
bin/atm status >/dev/null 2>&1 || die_no_session
# flush any pending input before capturing (plugin floats never prompt)
docker exec "$CONTAINER" tmux send-keys -t 0 Enter
sleep 0.4

capture() { # $1 = label
  echo ""
  echo "===== screen: $1 ====="
  docker exec "$CONTAINER" tmux capture-pane -p -t 0 | sed -e 's/[[:space:]]*$//' | grep -v '^$'
}

capture "collaboration enabled, buffer untouched"

echo ""
echo "== agent: consume the human's input, then claim the last line =="
CHID="$(bin/atm changes --all | tail -1 \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')"
bin/atm consume --id "$CHID" >/dev/null || exit 1
CID="$(bin/atm claim --expect "Hello from the human." \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["claim_id"])')"
bin/atm push --claim "$CID" --expect "Hello from the human." --text "Watch me type live." \
  --timeout 30 >tmp/demo-submit.out 2>&1 || {
  echo "write failed:"
  cat tmp/demo-submit.out
  exit 1
}
sleep 0.4
capture "write applied to the live buffer"

echo ""
echo "== the agent claims the tail and keeps typing where it ended =="
CID="$(bin/atm claim --expect "Watch me type live." --insert-after \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["claim_id"])')"
bin/atm push --claim "$CID" --expect "" --text " One word at a time, while you watch." \
  --timeout 30 >tmp/demo-agent.out 2>&1 &
FAKE=$!
sleep 0.45
capture "mid-typing: the claimed region (A gutter) fills with words"
wait "$FAKE"
FAKE_RC=$?
if [ "$FAKE_RC" -ne 0 ]; then
  echo "agent write failed (rc=$FAKE_RC):"
  cat tmp/demo-agent.out
  exit 1
fi

echo ""
echo "== final screen =="
capture "sentence complete; the text is ordinary buffer text now"

echo ""
echo "== proof the FILE on disk is untouched (agent edits live in the buffer) =="
if grep -q "Watch me type live" demo/README.md; then
  echo "UNEXPECTED: file changed on disk"
else
  echo "demo/README.md on disk still ends with: $(tail -1 demo/README.md)"
fi

echo ""
echo "DEMO-DONE"
