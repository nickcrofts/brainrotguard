#!/usr/bin/env bash
# Install or update BrainRotGuard on the home server (Ubuntu + Docker).
#
#   sudo ./setup-shelly.sh
#
# First run: asks for the Telegram token, chat ID and PIN, then starts the app.
# Later runs: keep the saved settings and database, and rebuild with the latest
# code in this folder and the newest yt-dlp.
set -euo pipefail
umask 077

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST="${BRG_DEST:-/opt/brainrotguard}"
PORT=8085

die() { echo "Error: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "run this with sudo"
[ "$SRC" != "$DEST" ] || die "run this from the source folder, not from $DEST"
command -v docker >/dev/null || die "Docker isn't installed"

# Call the Telegram API. The URL goes in on stdin so the token never shows in ps.
telegram() {
    printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$BRG_BOT_TOKEN" "$1" \
        | curl -sS --max-time 15 -K - || true
}

ask_settings() {
    local reply code

    while :; do
        read -rsp "Telegram bot token (hidden as you paste): " BRG_BOT_TOKEN; echo
        [[ "$BRG_BOT_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]] || { echo "That doesn't look like a bot token."; continue; }
        reply="$(telegram getMe)"
        [[ "$reply" == *'"ok":true'* ]] && break
        echo "Telegram didn't accept that token. Try again."
    done

    # Anyone can message the bot, and names can be faked, so the admin is
    # whoever sends the one-time code shown only here.
    code="$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
    BRG_ADMIN_CHAT_ID=""
    echo "Open your bot in Telegram, press Start and send it this code: $code"
    for _ in 1 2 3; do
        read -rp "Press Enter once you've sent it: "
        BRG_ADMIN_CHAT_ID="$(telegram getUpdates | CODE="$code" python3 -c '
import json, os, sys
try:
    updates = json.load(sys.stdin).get("result", [])
except ValueError:
    updates = []
for u in updates:
    m = u.get("message") or {}
    chat = m.get("chat") or {}
    if chat.get("type") == "private" and str(m.get("text", "")).strip().lower() == os.environ["CODE"]:
        print(chat["id"])
        break
')"
        [ -z "$BRG_ADMIN_CHAT_ID" ] || { echo "Got it. Your chat ID is $BRG_ADMIN_CHAT_ID."; break; }
        echo "That code hasn't arrived yet."
    done
    until [[ "$BRG_ADMIN_CHAT_ID" =~ ^-?[0-9]+$ ]]; do
        read -rp "Your Telegram chat ID (a number): " BRG_ADMIN_CHAT_ID
    done

    BRG_PIN=""
    until [[ "$BRG_PIN" =~ ^[0-9]{4,}$ ]]; do
        read -rp "PIN your child will type (4 or more digits): " BRG_PIN
    done
}

if ! docker compose version >/dev/null 2>&1; then
    echo "Installing Docker Compose..."
    apt-get update -q
    DEBIAN_FRONTEND=noninteractive apt-get install -yq docker-compose-v2 docker-buildx
fi

if [ ! -f "$DEST/.env" ]; then
    ask_settings
fi

echo "Copying files to $DEST..."
mkdir -p "$DEST"
rsync -a --delete --no-owner --no-group \
    --exclude=/.env --exclude=/config.yaml --exclude=/.git --exclude=/.venv \
    "$SRC/" "$DEST/"
# The app inside the container isn't root, so the config must be readable.
[ -f "$DEST/config.yaml" ] || install -m 644 "$SRC/config.shelly.yaml" "$DEST/config.yaml"
chmod 700 "$DEST"

if [ ! -f "$DEST/.env" ]; then
    IP="$(hostname -I | awk '{print $1}')"
    printf 'BRG_BOT_TOKEN=%s\nBRG_ADMIN_CHAT_ID=%s\nBRG_PIN=%s\nBRG_BASE_URL=http://%s:%s\n' \
        "$BRG_BOT_TOKEN" "$BRG_ADMIN_CHAT_ID" "$BRG_PIN" "$IP" "$PORT" > "$DEST/.env"
fi
chmod 600 "$DEST/.env"

cd "$DEST"
compose() { docker compose -f docker-compose.shelly.yml "$@"; }

echo "Building (a few minutes)..."
compose build --pull --no-cache
compose up -d

echo "Waiting for the app to start..."
for _ in $(seq 30); do
    if curl -fsS -o /dev/null --max-time 3 "http://127.0.0.1:$PORT/login" 2>/dev/null; then
        echo
        echo "BrainRotGuard is running: $(sed -n 's/^BRG_BASE_URL=//p' .env)"
        exit 0
    fi
    sleep 2
done
compose logs --tail 40
die "the app didn't answer on port $PORT; see the log above"
