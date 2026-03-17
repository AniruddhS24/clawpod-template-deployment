FROM node:22-bookworm-slim

# System packages (Debian equivalents)
RUN apt-get update && apt-get install -y --no-install-recommends \
    bash curl jq git tini make cmake g++ build-essential \
    python3 python3-pip python3-numpy procps psmisc ca-certificates gnupg \
    && rm -rf /var/lib/apt/lists/*

# Install Google Chrome stable (for OpenClaw browser tools)
RUN curl -fsSL https://dl.google.com/linux/linux_signing_key.pub \
    | gpg --dearmor -o /usr/share/keyrings/google-chrome.gpg \
    && echo "deb [arch=amd64 signed-by=/usr/share/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main" \
    > /etc/apt/sources.list.d/google-chrome.list \
    && apt-get update && apt-get install -y --no-install-recommends google-chrome-stable \
    && rm -rf /var/lib/apt/lists/*

# Display stack: Xvfb + window manager + VNC + nginx
RUN apt-get update && apt-get install -y --no-install-recommends \
    xvfb openbox x11vnc x11-utils nginx \
    && rm -rf /var/lib/apt/lists/*

# noVNC (web-based VNC client) + websockify
RUN git clone --depth 1 https://github.com/novnc/noVNC.git /opt/noVNC \
    && git clone --depth 1 https://github.com/novnc/websockify.git /opt/noVNC/utils/websockify \
    && ln -s /opt/noVNC/vnc.html /opt/noVNC/index.html

# Install GitHub CLI
RUN curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
    | dd of=/usr/share/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
    | tee /etc/apt/sources.list.d/github-cli.list > /dev/null \
    && apt-get update && apt-get install -y gh && rm -rf /var/lib/apt/lists/*

# Install Infisical CLI (for secrets management — fetches secrets at runtime)
RUN curl -1sLf 'https://dl.cloudsmith.io/public/infisical/infisical-cli/setup.deb.sh' | bash \
    && apt-get update && apt-get install -y infisical && rm -rf /var/lib/apt/lists/*

RUN npm install -g openclaw@2026.3.2 clawhub@0.7.0

ENV HOME=/root
ENV OPENCLAW_HOME=/root

RUN openclaw plugins install @blaxel/openclaw-skill
RUN openclaw plugins enable blaxel-sandbox

COPY nginx.conf /etc/nginx/nginx.conf
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENTRYPOINT ["tini", "--", "/entrypoint.sh"]
