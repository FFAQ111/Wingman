# Reactive（Wingman）開發容器：Foundry（合約、腳本、本機 anvil）＋ Claude Code。
# VS Code 透過 devcontainer.json 用這個檔；沒有 VS Code 時，在 WSL 直接用 docker 建：
#   docker build -t reactive ~/Reactive/.devcontainer
#   docker run -d --name Reactive \
#     --label devcontainer.local_folder="$HOME/Reactive" \
#     --label devcontainer.config_file="$HOME/Reactive/.devcontainer/devcontainer.json" \
#     -v "$HOME/Reactive":/workspaces/Reactive \
#     --mount source=reactive-foundry-keystores,target=/home/node/.foundry/keystores,type=volume \
#     --mount source=claude-code-config,target=/claude-config,type=volume \
#     reactive
# 兩個 label 讓 VS Code 認得這個容器，「Reopen in Container」會直接接上，不會再建一個同名的。
FROM mcr.microsoft.com/devcontainers/javascript-node:24-bookworm

# Foundry 官方預編譯檔（forge、cast、anvil、chisel、solar）。要升級就改版本號再重建容器。
ARG FOUNDRY_VERSION=v1.10.1
RUN curl -fsSL "https://github.com/foundry-rs/foundry/releases/download/${FOUNDRY_VERSION}/foundry_${FOUNDRY_VERSION}_linux_amd64.tar.gz" \
    | tar -xz --no-same-owner -C /usr/local/bin

# 具名 volume 的掛載點。新 volume 第一次掛上時會沿用這個目錄的擁有者，
# 所以要先建好並交給 node，cast wallet 和 Claude Code 才寫得進去。
RUN mkdir -p /home/node/.foundry/keystores /claude-config \
    && chown -R node:node /home/node/.foundry /claude-config

USER node
# Claude Code 用 node 身分裝，之後才能自己更新。
RUN npm install -g @anthropic-ai/claude-code

ENV CLAUDE_CONFIG_DIR=/claude-config
WORKDIR /workspaces/Reactive
CMD ["sleep", "infinity"]
