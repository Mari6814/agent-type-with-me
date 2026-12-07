#!/bin/sh
# Runs INSIDE the recording container (started by demo/record_lib.sh): one
# frame per tick until tmp/rec-stop exists. A frame is the pane's text plus
#   @@T <seconds>        when it was taken (/proc/uptime: busybox has no %N)
#   @@PROBE <you row> <you col> <agent row> <agent col> <mode>
#   @@CAPTION <text>     what the recording script says is happening
i=0
while [ ! -f /workspace/tmp/rec-stop ]; do
  f="/workspace/tmp/rec-frames/f$(printf %05d "$i").txt"
  t=$(cut -d' ' -f1 /proc/uptime)
  text=$(tmux capture-pane -p -t 0 2>/dev/null)
  probe=$(nvim --server /tmp/rec.sock --remote-expr \
    'luaeval("dofile(\"/workspace/demo/rec_probe.lua\")")' 2>/dev/null)
  caption=$(cat /workspace/tmp/rec-caption 2>/dev/null)
  printf '%s\n@@T %s\n@@PROBE %s\n@@CAPTION %s\n' "$text" "$t" "$probe" "$caption" >"$f"
  i=$((i + 1))
  sleep "${FRAME_S:-0.06}"
done
