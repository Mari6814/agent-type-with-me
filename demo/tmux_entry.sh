#!/bin/sh
# Runs INSIDE the sandbox container: start nvim under the tmux pane with the
# one-time temp config (XDG placement identical to sandbox/nvim-docker).
# $1 (optional): the file to open, default demo/README.md.
set -e
S="$(mktemp -d "${TMPDIR:-/tmp}/atmcfg.XXXXXX")"
mkdir -p "$S/nvim" "$HOME"
cp /workspace/sandbox/init.lua "$S/nvim/init.lua"
export XDG_CONFIG_HOME="$S"
cd /workspace
exec nvim --listen /tmp/rec.sock "${1:-demo/README.md}"
