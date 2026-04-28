# yubi-auth

Tiny YubiKey gate for nginx, packaged as a single Docker container. Sits in
front of an upstream site and either:

* lets the request through if the client IP matches the **whitelist**, or
* shows a minimalistic page asking the user to **Enter your YubiKey**, validates
  the OTP through the Yubico cloud, sets an HMAC‑signed session cookie, and
  only then proxies the request to the upstream.

Designed to be wired into nginx via [`auth_request`](https://nginx.org/en/docs/http/ngx_http_auth_request_module.html).

```
client ──► nginx (host) ──► auth_request /_auth ──► yubi-auth (Docker, 127.0.0.1:8000) /auth
                                                     ├ IP in whitelist          → 200
                                                     ├ valid session cookie     → 200
                                                     └ otherwise                → 401
                ▲                                    │
                └─────── on 401: 302 → /_auth/login?next=$request_uri ──────────┘
                ▼
          mamba-front.kube.td.systems  (only after 200)
```

## Storage

A single `config.yaml` (kept outside git, rendered from `config.yaml.example`):

```yaml
whitelist:
  - 192.168.0.0/24
  - 10.0.0.0/8

keys:
  - public_id: ccccccbllcrb       # first 12 chars of any OTP from the key
    comment: "miv — main YubiKey" # free-form, used in logs
    enabled: true
```

Edits are picked up automatically (the file mtime is checked on every request)
— no container restart needed when adding/removing/disabling keys.

Secrets (`SESSION_SECRET`, Yubico API credentials) live in a separate `.env`
file outside the repo and are loaded by compose.

## Repo layout

```
yubi-auth/
├── app.py                       # Flask app: /auth, /login, /logout, /healthz
├── templates/login.html         # minimalistic “Enter your YubiKey” page
├── requirements.txt
├── Dockerfile
├── docker-compose.yml           # binds 127.0.0.1:8000, mounts config.yaml
├── .dockerignore
├── config.yaml.example          # whitelist + keys (with comments)
├── .env.example                 # SESSION_SECRET, YUBICO_*, …
├── .gitignore                   # .env / config.yaml / venv stay local
├── README.md
└── deploy/
    ├── install.sh               # installs Docker, syncs to /opt, brings up compose
    └── nginx.conf.example       # auth_request → /_auth, fallback → /_auth/login
```

## Quick start (local)

```bash
git clone <this repo>
cd yubi-auth

cp config.yaml.example config.yaml
cp .env.example .env

# Edit .env:
#   SESSION_SECRET=$(openssl rand -hex 32)
#   YUBICO_CLIENT_ID=...
#   YUBICO_SECRET_KEY=...
#   COOKIE_SECURE=0          # localhost is plain HTTP

docker compose up --build
# → http://127.0.0.1:8000/login
```

`/auth` is the internal endpoint nginx hits via `auth_request`; for a quick
manual test you can simulate the whitelist hit:

```bash
curl -i -H 'X-Real-IP: 192.168.0.50' http://127.0.0.1:8000/auth   # → 200
curl -i -H 'X-Real-IP: 8.8.8.8'      http://127.0.0.1:8000/auth   # → 401
```

## Deploy on 192.168.0.20

```bash
# 1. on your laptop — push the project to the server
rsync -a --exclude '.git' --exclude 'venv' --exclude '.env' --exclude 'config.yaml' \
    ~/projects/yubi-auth/ root@192.168.0.20:/root/yubi-auth/

# 2. on the server
ssh root@192.168.0.20
cd /root/yubi-auth
bash deploy/install.sh
```

The installer will:

* install Docker Engine + the compose plugin (skipped if already present),
* sync the code into `/opt/yubi-auth`,
* create `/etc/yubi-auth/yubi-auth.env` (with a fresh `SESSION_SECRET`) and
  `/etc/yubi-auth/config.yaml` from the examples on first run,
* symlink them into `/opt/yubi-auth/` so `docker compose` picks them up,
* `docker compose build && up -d`.

After the first run:

```bash
# fill in Yubico API credentials
vim /etc/yubi-auth/yubi-auth.env
cd /opt/yubi-auth && docker compose restart

# add/remove keys + whitelist any time, no restart needed
vim /etc/yubi-auth/config.yaml
```

## Wire nginx (on the host)

```bash
cp deploy/nginx.conf.example /etc/nginx/sites-available/mamba.conf
ln -s /etc/nginx/sites-available/mamba.conf /etc/nginx/sites-enabled/
nginx -t && systemctl reload nginx
```

The container exposes `127.0.0.1:8000` on the host — only nginx can reach it.

Verify end‑to‑end:

```bash
# whitelisted client → straight through
curl -I http://192.168.0.20/

# external client (simulate via X-Forwarded-For if real_ip is configured)
# → 302 to /_auth/login
```

## Operations

| Task                          | Command                                                       |
| ----------------------------- | ------------------------------------------------------------- |
| container status              | `docker compose -f /opt/yubi-auth/docker-compose.yml ps`      |
| live logs                     | `docker compose -f /opt/yubi-auth/docker-compose.yml logs -f` |
| restart after editing `.env`  | `cd /opt/yubi-auth && docker compose restart`                 |
| add/disable a key             | edit `/etc/yubi-auth/config.yaml` (no restart)                |
| revoke all sessions           | rotate `SESSION_SECRET`, `docker compose restart`             |
| update code                   | re-run `bash deploy/install.sh`                               |
| health check                  | `curl http://127.0.0.1:8000/healthz`                          |

## Security notes

* Session is a stateless HMAC token (`public_id|exp|HMAC-SHA256`). Rotating
  `SESSION_SECRET` invalidates every issued cookie immediately.
* OTP validation goes to `api.yubico.com` (replay protection is on Yubico’s
  side). For air-gapped setups you can point `Yubico(...)` at a self‑hosted
  `yubikey-val`.
* The container runs as a non-root user, mounts `config.yaml` read-only, and is
  bound to `127.0.0.1` only — public traffic always goes through nginx.
* `auth_request` is GET-only and forwards the cookie; uploads/streams are not
  buffered through the auth service.
* The login page itself has no JS, no third-party assets, and no input outside
  the OTP field — minimises phishing/UI-redress risk.
