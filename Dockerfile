# Neovim sandbox for agent-type-with-me.
#
# The container is started by bin/nvim-docker with the repo bind-mounted at
# /workspace and HOME/XDG_* pointed at /workspace subdirectories, so every file
# nvim reads or writes lives inside this repository.
FROM alpine:3.20

RUN apk add --no-cache neovim tmux

WORKDIR /workspace
