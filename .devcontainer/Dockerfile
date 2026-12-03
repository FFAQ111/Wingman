# Reactive (Wingman) dev container: Foundry (contracts, scripts, local anvil) + Claude Code.
# VS Code uses this file through devcontainer.json. Without VS Code, build it with docker in WSL:
#   docker build -t reactive ~/Reactive/.devcontainer
#   docker run -d --name Reactive \
#     --label devcontainer.local_folder="$HOME/Reactive" \
#     --label devcontainer.config_file="$HOME/Reactive/.devcontainer/devcontainer.json" \
#     -v "$HOME/Reactive":/workspaces/Reactive \
#     --mount source=reactive-foundry-keystores,target=/home/node/.foundry/keystores,type=volume \
#     --mount source=claude-code-config,target=/claude-config,type=volume \
#     reactive
# The two labels let VS Code recognize this container, so "Reopen in Container" attaches to it
# instead of creating another one with the same name.
FROM mcr.microsoft.com/devcontainers/javascript-node:24-bookworm

# Official Foundry prebuilt binaries (forge, cast, anvil, chisel, solar).
# To upgrade, change the version and rebuild the container.
ARG FOUNDRY_VERSION=v1.10.1
RUN curl -fsSL "https://github.com/foundry-rs/foundry/releases/download/${FOUNDRY_VERSION}/foundry_${FOUNDRY_VERSION}_linux_amd64.tar.gz" \
    | tar -xz --no-same-owner -C /usr/local/bin

# Mount points for the named volumes. A new volume takes the owner of this directory the first
# time it is mounted, so create it up front and give it to node; otherwise cast wallet and
# Claude Code cannot write to it.
RUN mkdir -p /home/node/.foundry/keystores /claude-config \
    && chown -R node:node /home/node/.foundry /claude-config

USER node
# Install Claude Code as node so it can update itself later.
RUN npm install -g @anthropic-ai/claude-code

ENV CLAUDE_CONFIG_DIR=/claude-config
WORKDIR /workspaces/Reactive
CMD ["sleep", "infinity"]
