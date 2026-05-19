#!/bin/bash
set -e

SERVER="root@YOUR_SERVER_IP"
KEY="$HOME/.ssh/hetzner"

echo "→ Uploading server files..."
rsync -az -e "ssh -i $KEY" \
  --exclude='venv' --exclude='*.log' --exclude='data.db*' \
  --exclude='state.json' --exclude='config.json' --exclude='__pycache__' \
  --exclude='boot.sh' --exclude='start.sh' \
  "$(dirname "$0")/server/" \
  redditapp@YOUR_SERVER_IP:/home/redditapp/app/

echo "→ Restarting service..."
ssh -i "$KEY" "$SERVER" "systemctl restart reddit-alert"

echo "→ Checking status..."
ssh -i "$KEY" "$SERVER" "systemctl is-active reddit-alert"

echo "✓ Done — https://api.reddit-alert.com/health"
