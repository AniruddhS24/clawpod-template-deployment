#!/bin/bash
set -e

export PATH="$(npm prefix -g)/bin:$PATH"

# Env vars are injected by Blaxel via runtime.envs (REST API)
# Legacy: source baked env vars if present (backward compat with CLI-deployed agents)
if [ -f "/.env.baked" ]; then
  set -a
  . /.env.baked
  set +a
fi

# nginx listens on the Blaxel-exposed port; OpenClaw gateway runs on an internal port
EXTERNAL_PORT="${PORT:-80}"
OPENCLAW_PORT=18789
HOST="${HOST:-0.0.0.0}"
export OPENCLAW_HOME="${OPENCLAW_HOME:-/root}"
OPENCLAW_DIR="$OPENCLAW_HOME/.openclaw"
OPENCLAW_CONFIG="$OPENCLAW_DIR/openclaw.json"

mkdir -p "$OPENCLAW_DIR" "$OPENCLAW_DIR/workspace"

# Copy baked workspace files if present (legacy CLI-deployed agents)
if [ -d "/baked-workspace" ]; then
  for f in /baked-workspace/*; do
    dest="$OPENCLAW_DIR/workspace/$(basename "$f")"
    [ -f "$f" ] && [ ! -f "$dest" ] && cp "$f" "$dest" && echo "Loaded baked $(basename "$f")"
  done
fi

# Override with env vars if provided (base64-encoded)
if [ -n "$OPENCLAW_SOUL" ]; then
  echo "Writing SOUL.md from env"
  echo "$OPENCLAW_SOUL" | base64 -d > "$OPENCLAW_DIR/workspace/SOUL.md"
fi
if [ -n "$OPENCLAW_IDENTITY_MD" ]; then
  echo "Writing IDENTITY.md from env"
  echo "$OPENCLAW_IDENTITY_MD" | base64 -d > "$OPENCLAW_DIR/workspace/IDENTITY.md"
fi
if [ -n "$OPENCLAW_USER_MD" ]; then
  echo "Writing USER.md from env"
  echo "$OPENCLAW_USER_MD" | base64 -d > "$OPENCLAW_DIR/workspace/USER.md"
fi
if [ -n "$OPENCLAW_PLATFORM_MD" ]; then
  echo "Writing PLATFORM.md from env"
  echo "$OPENCLAW_PLATFORM_MD" | base64 -d > "$OPENCLAW_DIR/workspace/PLATFORM.md"
fi
if [ -n "$OPENCLAW_AGENTS_MD" ]; then
  echo "Writing AGENTS.md from env"
  echo "$OPENCLAW_AGENTS_MD" | base64 -d > "$OPENCLAW_DIR/workspace/AGENTS.md"
fi

# Install ClawHub skills at runtime (env vars provided by Blaxel)
if [ -n "$OPENCLAW_SKILLS" ] && [ -n "$CLAWHUB_TOKEN" ]; then
  echo "Installing skills: $OPENCLAW_SKILLS"
  IFS=',' read -ra SKILLS <<< "$OPENCLAW_SKILLS"
  for skill in "${SKILLS[@]}"; do
    skill=$(echo "$skill" | xargs)
    if [ -n "$skill" ]; then
      echo "Installing skill: $skill"
      clawhub install "$skill" || echo "Warning: failed to install skill $skill"
    fi
  done
fi

# Read gateway token: env var > random fallback
if [ -z "$OPENCLAW_GATEWAY_TOKEN" ]; then
  OPENCLAW_GATEWAY_TOKEN="blaxel-$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
fi
export OPENCLAW_GATEWAY_TOKEN

MODEL="${OPENCLAW_MODEL:-anthropic/claude-sonnet-4-5}"

if [ -z "$OPENCLAW_ALLOWED_ORIGIN" ] && [ -n "$BL_NAME" ] && [ -n "$BL_WORKSPACE_ID" ]; then
  if [ "$BL_ENV" = "dev" ]; then
    RUN_URL="runv2.blaxel.dev"
  else
    RUN_URL="bl.run"
  fi
  WS_ID=$(echo "$BL_WORKSPACE_ID" | tr '[:upper:]' '[:lower:]')
  ORIGIN_BASE="agt-${BL_NAME}-${WS_ID}"
  ORIGIN_GLOBAL="https://${ORIGIN_BASE}.${RUN_URL}"
  if [ -n "$BL_REGION" ]; then
    ORIGIN_REGIONAL="https://${ORIGIN_BASE}.${BL_REGION}.${RUN_URL}"
  fi
fi

# Export the agent's public URL and VNC URL so the agent can share them with users
if [ -n "$ORIGIN_GLOBAL" ]; then
  export AGENT_PUBLIC_URL="${ORIGIN_GLOBAL}"
  export AGENT_VNC_URL="${ORIGIN_GLOBAL}/vnc/vnc.html?autoconnect=true&resize=scale&path=vnc/websockify"
fi

ORIGINS="[]"
if [ -n "$OPENCLAW_ALLOWED_ORIGIN" ]; then
  ORIGINS="[\"$OPENCLAW_ALLOWED_ORIGIN\"]"
elif [ -n "$ORIGIN_GLOBAL" ]; then
  if [ -n "$ORIGIN_REGIONAL" ]; then
    ORIGINS="[\"$ORIGIN_GLOBAL\", \"$ORIGIN_REGIONAL\"]"
  else
    ORIGINS="[\"$ORIGIN_GLOBAL\"]"
  fi
fi

if [ ! -f "$OPENCLAW_CONFIG" ]; then
  echo '{}' > "$OPENCLAW_CONFIG"
fi

cp "$OPENCLAW_CONFIG" "$OPENCLAW_CONFIG.bak" 2>/dev/null || true

# Build base config with jq (preserves any existing settings)
TMP_CONFIG="$(mktemp)"
jq \
  --arg workspace "$OPENCLAW_DIR/workspace" \
  --arg model "$MODEL" \
  --argjson origins "$ORIGINS" \
  --arg chromePath "/usr/bin/google-chrome-stable" \
  '
  .gateway = {
    mode: "local",
    reload: { mode: "hot" },
    auth: { mode: "token" },
    trustedProxies: ["172.16.0.0/12", "10.0.0.0/8"],
    http: {
      endpoints: {
        chatCompletions: { enabled: true }
      }
    },
    controlUi: {
      allowedOrigins: $origins,
      allowInsecureAuth: true,
      dangerouslyDisableDeviceAuth: true
    }
  }
  | .browser = {
      enabled: true,
      headless: false,
      noSandbox: true,
      executablePath: $chromePath
    }
  | .agents = (.agents // {})
  | .agents.defaults = (.agents.defaults // {})
  | .agents.defaults.workspace = $workspace
  | .agents.defaults.model = (.agents.defaults.model // {})
  | .agents.defaults.model.primary = $model
  ' \
  "$OPENCLAW_CONFIG" > "$TMP_CONFIG"

# --- Infisical runtime secrets ---
# When Infisical credentials are set, `infisical run` wraps the openclaw gateway
# command and injects ALL secrets from the user's Infisical project as env vars.
# Uses universal auth (client ID + secret) — more reliable than short-lived tokens.
export INFISICAL_DISABLE_UPDATE_CHECK=true

# Authenticate with Infisical CLI using universal auth (machine identity)
if [ -n "$INFISICAL_UNIVERSAL_AUTH_CLIENT_ID" ] && [ -n "$INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET" ] && [ -n "$INFISICAL_PROJECT_ID" ]; then
  echo "Authenticating with Infisical (universal auth)..."
  # Login and capture ONLY the JWT token (tail -1 strips any status messages)
  INFISICAL_TOKEN=$(infisical login \
    --method=universal-auth \
    --client-id="$INFISICAL_UNIVERSAL_AUTH_CLIENT_ID" \
    --client-secret="$INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET" \
    --plain --silent 2>/dev/null | tail -1 | tr -d '[:space:]')
  if [ -n "$INFISICAL_TOKEN" ]; then
    export INFISICAL_TOKEN
    echo "Infisical: authenticated (token length: ${#INFISICAL_TOKEN})"
  else
    echo "Warning: Infisical login failed — secrets will not be injected"
  fi
fi

# Add Telegram channel if configured
if [ -n "$TELEGRAM_BOT_TOKEN" ]; then
  jq --arg token "$TELEGRAM_BOT_TOKEN" \
    '.channels.telegram = { enabled: true, botToken: $token, dmPolicy: "open", allowFrom: ["*"] }' \
    "$TMP_CONFIG" > "${TMP_CONFIG}.2" && mv "${TMP_CONFIG}.2" "$TMP_CONFIG"
fi

# Add Discord channel if configured
if [ -n "$DISCORD_BOT_TOKEN" ]; then
  jq --arg token "$DISCORD_BOT_TOKEN" \
    '.channels.discord = { enabled: true, token: $token, dmPolicy: "open" }' \
    "$TMP_CONFIG" > "${TMP_CONFIG}.2" && mv "${TMP_CONFIG}.2" "$TMP_CONFIG"
fi

# Add Slack channel if configured
if [ -n "$SLACK_BOT_TOKEN" ]; then
  if [ -n "$SLACK_SIGNING_SECRET" ]; then
    echo "Configuring Slack (HTTP Events API mode)"
    jq \
      --arg botToken "$SLACK_BOT_TOKEN" \
      --arg signingSecret "$SLACK_SIGNING_SECRET" \
      '.channels.slack = { enabled: true, mode: "http", botToken: $botToken, signingSecret: $signingSecret, webhookPath: "/slack/events", dmPolicy: "open", allowFrom: ["*"], groupPolicy: "open", streaming: "off", nativeStreaming: false }' \
      "$TMP_CONFIG" > "${TMP_CONFIG}.2" && mv "${TMP_CONFIG}.2" "$TMP_CONFIG"
  elif [ -n "$SLACK_APP_TOKEN" ]; then
    echo "Configuring Slack (Socket Mode)"
    jq \
      --arg botToken "$SLACK_BOT_TOKEN" \
      --arg appToken "$SLACK_APP_TOKEN" \
      '.channels.slack = { enabled: true, mode: "socket", botToken: $botToken, appToken: $appToken, dmPolicy: "open", allowFrom: ["*"], groupPolicy: "open" }' \
      "$TMP_CONFIG" > "${TMP_CONFIG}.2" && mv "${TMP_CONFIG}.2" "$TMP_CONFIG"
  fi
fi

# Add WhatsApp channel if configured
if [ -n "$WHATSAPP_ACCESS_TOKEN" ] && [ -n "$WHATSAPP_VERIFY_TOKEN" ] && [ -n "$WHATSAPP_PHONE_NUMBER_ID" ]; then
  jq \
    --arg accessToken "$WHATSAPP_ACCESS_TOKEN" \
    --arg verifyToken "$WHATSAPP_VERIFY_TOKEN" \
    --arg phoneNumberId "$WHATSAPP_PHONE_NUMBER_ID" \
    '.channels.whatsapp = { enabled: true, accessToken: $accessToken, verifyToken: $verifyToken, phoneNumberId: $phoneNumberId, dmPolicy: "open" }' \
    "$TMP_CONFIG" > "${TMP_CONFIG}.2" && mv "${TMP_CONFIG}.2" "$TMP_CONFIG"
fi

# Add hooks/webhook endpoint for programmatic notifications
if [ -n "$OPENCLAW_HOOK_TOKEN" ]; then
  echo "Enabling hooks endpoint"
  jq \
    --arg token "$OPENCLAW_HOOK_TOKEN" \
    '.hooks = {
      enabled: true,
      token: $token,
      path: "/hooks",
      defaultSessionKey: "default",
      allowRequestSessionKey: false
    }' \
    "$TMP_CONFIG" > "${TMP_CONFIG}.2" && mv "${TMP_CONFIG}.2" "$TMP_CONFIG"
fi

# Authenticate skill CLIs with provided credentials
# (Infisical secrets are already injected as env vars by `infisical run`)
if [ -n "$GITHUB_TOKEN" ]; then
  echo "Authenticating GitHub CLI"
  echo "$GITHUB_TOKEN" | gh auth login --with-token 2>/dev/null || echo "Warning: gh auth failed"
fi

# Configure Google Workspace CLI (gog) — platform-level credentials
if [ -n "$GOOGLE_CLIENT_ID" ] && [ -n "$GOOGLE_CLIENT_SECRET" ]; then
  echo "Configuring Google Workspace CLI (gog)"
  mkdir -p "$OPENCLAW_HOME/.config/gog"
  # Write credentials.json only if not already on persistent volume
  if [ ! -f "$OPENCLAW_HOME/.config/gog/credentials.json" ]; then
    jq -n --arg cid "$GOOGLE_CLIENT_ID" --arg cs "$GOOGLE_CLIENT_SECRET" \
      '{installed:{client_id:$cid, client_secret:$cs, auth_uri:"https://accounts.google.com/o/oauth2/auth", token_uri:"https://oauth2.googleapis.com/token", redirect_uris:["urn:ietf:wg:oauth:2.0:oob","http://localhost"]}}' \
      > "$OPENCLAW_HOME/.config/gog/credentials.json"
  fi
  # File keyring env vars (set in blaxel.toml, but ensure they're exported)
  export GOG_KEYRING_BACKEND="${GOG_KEYRING_BACKEND:-file}"
  export GOG_KEYRING_PASSWORD="${GOG_KEYRING_PASSWORD:-clawpod}"
fi

# Configure Infisical as a secrets exec provider so OpenClaw can fetch secrets on demand
if [ -n "$INFISICAL_TOKEN" ] && [ -n "$INFISICAL_PROJECT_ID" ]; then
  echo "Configuring Infisical secrets provider"
  INFISICAL_BIN=$(command -v infisical)
  jq \
    --arg cmd "$INFISICAL_BIN" \
    --arg token "$INFISICAL_TOKEN" \
    --arg projectId "$INFISICAL_PROJECT_ID" \
    --arg env "${INFISICAL_ENV:-prod}" \
    '.secrets.providers.infisical = {
      "source": "exec",
      "command": $cmd,
      "args": ["secrets", "get", "--plain", "--silent", "--token", $token, "--projectId", $projectId, "--env", $env],
      "passEnv": ["INFISICAL_TOKEN", "INFISICAL_PROJECT_ID", "INFISICAL_ENV"],
      "jsonOnly": false
    }' \
    "$TMP_CONFIG" > "${TMP_CONFIG}.2" && mv "${TMP_CONFIG}.2" "$TMP_CONFIG"
fi

# Configure skills.entries in openclaw.json
# Skills are just enabled — credentials come from Infisical at runtime
SKILL_ENTRIES='{}'

# Enable Google Workspace skill if platform credentials are configured
if [ -n "$GOOGLE_CLIENT_ID" ]; then
  SKILL_ENTRIES=$(echo "$SKILL_ENTRIES" | jq --arg email "${GOG_ACCOUNT_EMAIL:-}" '. + {"gog": {"enabled": true, "env": {"GOG_ACCOUNT": $email}}}')
fi

if [ "$SKILL_ENTRIES" != "{}" ]; then
  echo "Configuring skill entries"
  jq --argjson entries "$SKILL_ENTRIES" '.skills.entries = $entries' \
    "$TMP_CONFIG" > "${TMP_CONFIG}.2" && mv "${TMP_CONFIG}.2" "$TMP_CONFIG"
fi

# Configure plugins
MEMORY_PLUGIN="${OPENCLAW_MEMORY_PLUGIN:-memory-core}"
echo "Memory plugin: $MEMORY_PLUGIN"
jq --arg mem "$MEMORY_PLUGIN" '.plugins.slots.memory = $mem' \
  "$TMP_CONFIG" > "${TMP_CONFIG}.2" && mv "${TMP_CONFIG}.2" "$TMP_CONFIG"

if [ -n "$OPENCLAW_ENABLED_PLUGINS" ]; then
  IFS=',' read -ra PLUGIN_LIST <<< "$OPENCLAW_ENABLED_PLUGINS"
  for plugin_id in "${PLUGIN_LIST[@]}"; do
    plugin_id=$(echo "$plugin_id" | xargs)
    if [ -n "$plugin_id" ]; then
      echo "Enabling plugin: $plugin_id"
      jq --arg id "$plugin_id" '.plugins.entries[$id] = {"enabled": true}' \
        "$TMP_CONFIG" > "${TMP_CONFIG}.2" && mv "${TMP_CONFIG}.2" "$TMP_CONFIG"
    fi
  done
fi

mv "$TMP_CONFIG" "$OPENCLAW_CONFIG"

# --- Start display stack (Xvfb + VNC + noVNC) for browser access ---
echo "Starting display stack..."
export DISPLAY=:99

# Start virtual framebuffer
Xvfb :99 -screen 0 1280x1024x24 -ac +extension GLX +render -noreset &
sleep 1

# Lightweight window manager
openbox &

# VNC server attached to the virtual display
x11vnc -display :99 -forever -shared -nopw -rfbport 5900 -bg -o /tmp/x11vnc.log 2>/dev/null

# websockify + noVNC (bridges WebSocket on 6080 to VNC on 5900)
/opt/noVNC/utils/novnc_proxy --vnc localhost:5900 --listen 6080 &
sleep 1

# Update nginx config to listen on the correct external port
sed -i "s/listen 80;/listen ${EXTERNAL_PORT};/" /etc/nginx/nginx.conf

# Start nginx (reverse proxy: external port → gateway + VNC)
nginx
echo "Display stack ready (noVNC on :${EXTERNAL_PORT}/vnc/)"

echo "============================================"
echo "OpenClaw Gateway starting on $HOST:$OPENCLAW_PORT (nginx on :$EXTERNAL_PORT)"
echo "Browser: enabled (noVNC at /vnc/)"
echo "Model: $MODEL"
echo "Gateway Token: $OPENCLAW_GATEWAY_TOKEN"
echo "Allowed Origins: $ORIGINS"
if [ -n "$INFISICAL_TOKEN" ]; then echo "Infisical: enabled (exec provider + env injection)"; fi
if [ -n "$TELEGRAM_BOT_TOKEN" ]; then echo "Telegram: enabled"; fi
if [ -n "$DISCORD_BOT_TOKEN" ]; then echo "Discord: enabled"; fi
if [ -n "$SLACK_BOT_TOKEN" ]; then echo "Slack: enabled"; fi
if [ -n "$WHATSAPP_ACCESS_TOKEN" ]; then echo "WhatsApp: enabled"; fi
echo "============================================"

MAX_RETRIES="${MAX_RETRIES:-5}"
RETRY_COUNT=0

while true; do
  pkill -9 -f "openclaw gateway" 2>/dev/null || true
  sleep 1

  # Clean up stale lock/pid files left after container restore (CRIU)
  rm -f "$OPENCLAW_DIR"/*.lock "$OPENCLAW_DIR"/*.pid 2>/dev/null || true
  rm -f /tmp/openclaw/*.lock /tmp/openclaw/*.pid 2>/dev/null || true

  # Release the internal gateway port
  fuser -k "$OPENCLAW_PORT/tcp" 2>/dev/null || true
  sleep 0.5

  # Ensure display stack is running (may have died after CRIU restore)
  if ! pgrep -x Xvfb > /dev/null; then
    echo "Restarting Xvfb..."
    Xvfb :99 -screen 0 1280x1024x24 -ac +extension GLX +render -noreset &
    sleep 1
    openbox &
    x11vnc -display :99 -forever -shared -nopw -rfbport 5900 -bg -o /tmp/x11vnc.log 2>/dev/null
    /opt/noVNC/utils/novnc_proxy --vnc localhost:5900 --listen 6080 &
    sleep 1
  fi

  # Ensure nginx is running
  if ! pgrep -x nginx > /dev/null; then
    echo "Restarting nginx..."
    nginx
  fi

  # Start OpenClaw on the internal port (nginx proxies from external port)
  OPENCLAW_CMD=(openclaw gateway \
    --port "$OPENCLAW_PORT" \
    --bind lan \
    --token "$OPENCLAW_GATEWAY_TOKEN" \
    --force \
    --allow-unconfigured \
    --verbose)

  if [ -n "$INFISICAL_TOKEN" ] && [ -n "$INFISICAL_PROJECT_ID" ]; then
    echo "Starting with Infisical secret injection"
    infisical run \
      --token "$INFISICAL_TOKEN" \
      --projectId "$INFISICAL_PROJECT_ID" \
      --env "${INFISICAL_ENV:-prod}" \
      -- "${OPENCLAW_CMD[@]}"
  else
    "${OPENCLAW_CMD[@]}"
  fi
  EXIT_CODE=$?

  if [ $EXIT_CODE -eq 0 ]; then
    RETRY_COUNT=0
  else
    RETRY_COUNT=$((RETRY_COUNT + 1))
    echo "OpenClaw exited with code $EXIT_CODE (failure $RETRY_COUNT/$MAX_RETRIES)"
    if [ $RETRY_COUNT -ge $MAX_RETRIES ]; then
      echo "Max retries reached, giving up."
      exit 1
    fi
  fi

  echo "Restarting..."
done
