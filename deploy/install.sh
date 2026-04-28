#!/usr/bin/env bash
# Installer for yubi-auth on a Debian/Ubuntu host.
# Run as root on the target server (e.g. 192.168.0.20).
#
# Idempotent: re-running it updates code, deps and unit files.

set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "$0")/.." && pwd)}"
APP_DIR="/opt/yubi-auth"
ETC_DIR="/etc/yubi-auth"
LOG_DIR="/var/log/yubi-auth"
USER_NAME="yubiauth"

if [[ $EUID -ne 0 ]]; then
    echo "Run as root." >&2
    exit 1
fi

echo "==> Installing system packages"
apt-get update -y
apt-get install -y python3 python3-venv python3-pip nginx

echo "==> Creating service user"
id -u "$USER_NAME" &>/dev/null || useradd --system --home "$APP_DIR" --shell /usr/sbin/nologin "$USER_NAME"

echo "==> Syncing application code to $APP_DIR"
mkdir -p "$APP_DIR"
rsync -a --delete \
    --exclude '.git' \
    --exclude '.env' \
    --exclude 'config.yaml' \
    --exclude 'venv' \
    --exclude '__pycache__' \
    "$REPO_DIR/" "$APP_DIR/"
chown -R "$USER_NAME:$USER_NAME" "$APP_DIR"

echo "==> Creating Python virtualenv"
if [[ ! -d "$APP_DIR/venv" ]]; then
    sudo -u "$USER_NAME" python3 -m venv "$APP_DIR/venv"
fi
sudo -u "$USER_NAME" "$APP_DIR/venv/bin/pip" install --upgrade pip
sudo -u "$USER_NAME" "$APP_DIR/venv/bin/pip" install -r "$APP_DIR/requirements.txt"

echo "==> Preparing $ETC_DIR"
mkdir -p "$ETC_DIR"
chmod 750 "$ETC_DIR"
chown root:"$USER_NAME" "$ETC_DIR"

if [[ ! -f "$ETC_DIR/yubi-auth.env" ]]; then
    echo "    creating $ETC_DIR/yubi-auth.env from .env.example (FILL IN SECRETS!)"
    install -m 640 -o root -g "$USER_NAME" "$REPO_DIR/.env.example" "$ETC_DIR/yubi-auth.env"
    sed -i "s|^CONFIG_PATH=.*|CONFIG_PATH=$ETC_DIR/config.yaml|" "$ETC_DIR/yubi-auth.env"
    NEW_SECRET=$(openssl rand -hex 32)
    sed -i "s|^SESSION_SECRET=.*|SESSION_SECRET=$NEW_SECRET|" "$ETC_DIR/yubi-auth.env"
fi

if [[ ! -f "$ETC_DIR/config.yaml" ]]; then
    echo "    creating $ETC_DIR/config.yaml from config.yaml.example"
    install -m 640 -o root -g "$USER_NAME" "$REPO_DIR/config.yaml.example" "$ETC_DIR/config.yaml"
fi

echo "==> Preparing $LOG_DIR"
mkdir -p "$LOG_DIR"
chown "$USER_NAME:$USER_NAME" "$LOG_DIR"

echo "==> Installing systemd unit"
install -m 644 "$REPO_DIR/deploy/yubi-auth.service" /etc/systemd/system/yubi-auth.service
systemctl daemon-reload
systemctl enable --now yubi-auth
systemctl restart yubi-auth

echo
echo "==> Done."
echo "   1. Edit secrets:          $ETC_DIR/yubi-auth.env"
echo "   2. Edit keys / whitelist: $ETC_DIR/config.yaml"
echo "   3. After editing env:     systemctl restart yubi-auth"
echo "   4. Check status:          systemctl status yubi-auth"
echo "   5. Tail logs:             journalctl -u yubi-auth -f"
echo "   6. Wire nginx using deploy/nginx.conf.example."
