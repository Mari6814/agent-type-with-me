# Neovim sandbox for agent-type-with-me.
#
# The container is started by sandbox/nvim-docker with the repo bind-mounted
# at /workspace, a one-time config in container temp, and the collaboration
# session dir (host side) mounted at /state.
FROM alpine:3.20

RUN apk add --no-cache neovim tmux python3

WORKDIR /workspace
