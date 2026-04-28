#!/usr/bin/env bash
### Installer for yubi-auth on a Debian/Ubuntu host (e.g. 192.168.0.20).
### Runs the service in Docker via docker compose. Nginx is expected on the host.
#
### Usage (as root on the target server):
###     bash deploy/install.sh
#
### Idempotent: re-running rebuilds the image and restarts the container,
### preserving /etc/yubi-auth/{yubi-auth.env,config.yaml}.

set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "$0")/.." && pwd)}"
APP_DIR="/opt/yubi-auth"
ETC_DIR="/etc/yubi-auth"

if [[ $EUID -ne 0 ]]; then
    echo "Run as root." >&2
    exit 1
fi

### ── 1. docker engine + compose plugin ─────────────────────────────────────────
if ! command -v docker >/dev/null; then
    echo "==> Installing Docker Engine"
    apt-get update -y
    apt-get install -y ca-certificates curl gnupg
    install -m 0755 -d /etc/apt/keyrings
    if [[ ! -f /etc/apt/keyrings/docker.gpg ]]; then
        curl -fsSL https://download.docker.com/linux/debian/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
        chmod a+r /etc/apt/keyrings/docker.gpg
    fi
    . /etc/os-release
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
https://download.docker.com/linux/${ID} ${VERSION_CODENAME} stable" \
        > /etc/apt/sources.list.d/docker.list
    apt-get update -y
    apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    systemctl enable --now docker
fi

### ── 2. sync code into /opt/yubi-auth ──────────────────────────────────────────
echo "==> Syncing application code to $APP_DIR"
mkdir -p "$APP_DIR"
rsync -a --delete \
    --exclude '.git' \
    --exclude '.env' \
    --exclude 'config.yaml' \
    --exclude 'venv' \
    --exclude '.venv' \
    --exclude '__pycache__' \
    "$REPO_DIR/" "$APP_DIR/"

### ── 3. configuration in /etc/yubi-auth (persists across deploys) ──────────────
echo "==> Preparing $ETC_DIR"
mkdir -p "$ETC_DIR"
chmod 750 "$ETC_DIR"

if [[ ! -f "$ETC_DIR/yubi-auth.env" ]]; then
    echo "    creating $ETC_DIR/yubi-auth.env from .env.example (FILL IN SECRETS!)"
    install -m 600 -o root -g root "$REPO_DIR/.env.example" "$ETC_DIR/yubi-auth.env"
    sed -i "s|^CONFIG_PATH=.*|### CONFIG_PATH is fixed inside the container|" "$ETC_DIR/yubi-auth.env"
    sed -i "s|^BIND_ADDRESS=.*|### BIND_ADDRESS is fixed inside the container|" "$ETC_DIR/yubi-auth.env"
    NEW_SECRET=$(openssl rand -hex 32)
    sed -i "s|^SESSION_SECRET=.*|SESSION_SECRET=$NEW_SECRET|" "$ETC_DIR/yubi-auth.env"
fi

if [[ ! -f "$ETC_DIR/config.yaml" ]]; then
    echo "    creating $ETC_DIR/config.yaml from config.yaml.example"
    install -m 644 -o root -g root "$REPO_DIR/config.yaml.example" "$ETC_DIR/config.yaml"
fi

### Wire compose to use these files (symlinks, so editing /etc/yubi-auth/* is the
### single source of truth — both for ad-hoc `docker compose` runs from $APP_DIR
### and for the systemd unit below).
ln -sfn "$ETC_DIR/yubi-auth.env" "$APP_DIR/.env"
ln -sfn "$ETC_DIR/config.yaml"   "$APP_DIR/config.yaml"

### ── 4. build & start ──────────────────────────────────────────────────────────
echo "==> Building image and starting container"
cd "$APP_DIR"
docker compose pull --ignore-pull-failures || true
docker compose build
docker compose up -d --remove-orphans

### ── 5. summary ────────────────────────────────────────────────────────────────
cat <<EOF

==> Done.

   Config files (edit these — they survive redeploys):
     $ETC_DIR/yubi-auth.env     ### SESSION_SECRET, YUBICO_CLIENT_ID, YUBICO_SECRET_KEY
     $ETC_DIR/config.yaml       ### whitelist + authorised keys

   After editing yubi-auth.env:
     cd $APP_DIR && docker compose restart

   After editing config.yaml — nothing, it's reloaded on the fly.

   Useful commands:
     docker compose -f $APP_DIR/docker-compose.yml ps
     docker compose -f $APP_DIR/docker-compose.yml logs -f
     curl -s http://127.0.0.1:8000/healthz

   Next: wire nginx using deploy/nginx.conf.example.
EOF
