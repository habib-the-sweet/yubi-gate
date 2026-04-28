# yubi-gate

A small YubiKey gate for nginx, packaged as a single Docker container.
It sits in front of an upstream site and either:

- lets the request through if the client IP is in the **whitelist**, or
- shows a minimalistic page asking the user to **Enter your YubiKey**,
  validates the OTP through the Yubico cloud, sets an HMAC-signed session
  cookie bound to the browser's User-Agent, and only then proxies the
  request to the upstream.

Designed to be wired into nginx via [`auth_request`](https://nginx.org/en/docs/http/ngx_http_auth_request_module.html).

```
client ──► nginx (host) ──► auth_request /_auth ──► yubi-gate (Docker, 127.0.0.1:8000) /auth
                                                     ├─ IP in whitelist          → 200
                                                     ├─ valid session cookie     → 200
                                                     └─ otherwise                → 401
                ▲                                    │
                └─────── on 401: 302 → /_auth/login?next=$request_uri ──────────┘
                ▼
                upstream (only after 200)
```

## Features

- IP whitelist that bypasses the YubiKey prompt for trusted networks.
- YubiKey OTP validation via the Yubico cloud (`api.yubico.com`).
- Stateless HMAC-SHA256 session cookie:
  `public_id | exp | hash(User-Agent) | signature`. A cookie copied to a
  different client (different UA string) is rejected.
- Hot-reload of `config.yaml`: add/disable keys or change the session TTL
  without restarting the container.
- `limit_req` on the login endpoint (configured in nginx, sample provided).
- Container hardening: non-root user, `read_only` rootfs, `tmpfs` for `/tmp`,
  `cap_drop: ALL`, `no-new-privileges`.
- Login page with no JavaScript, no third-party assets, single input field.

## Storage

A single `config.yaml`, kept outside the repo, rendered from
`config.yaml.example`:

```yaml
session:
  ttl_seconds: 43200            ### 12 hours, hot-reloaded

whitelist:
  - 192.168.0.0/24
  - 10.0.0.0/8

keys:
  - public_id: ccccccbllcrb     ### first 12 chars of any OTP from the key
    comment: "miv — main key"   ### free-form text, shown in logs
    enabled: true
```

Edits are picked up automatically (file mtime is checked on every request).
No container restart is required when adding, disabling, or revoking keys.

Secrets (`SESSION_SECRET`, Yubico API credentials) live in a separate `.env`
file, also outside the repo, loaded by docker compose.

## Repository layout

```
yubi-gate/
├── app.py                   ### Flask app: /auth, /login, /logout, /healthz
├── templates/login.html     ### minimalistic "Enter your YubiKey" page
├── requirements.txt
├── Dockerfile
├── docker-compose.yml       ### binds 127.0.0.1:8000, mounts config.yaml ro, hardening
├── .dockerignore
├── config.yaml.example      ### session TTL + whitelist + keys (with comments)
├── .env.example             ### SESSION_SECRET, YUBICO_*, COOKIE_SECURE
├── .gitignore               ### .env / config.yaml / venv stay local
├── README.md
└── deploy/
    ├── install.sh           ### bootstrap: install Docker, sync code, bring up compose
    └── nginx.conf.example   ### server block with auth_request + limit_req
```

The installer uses `yubi-auth` as the on-disk service name for the container,
the `/opt/yubi-auth` code directory and the `/etc/yubi-auth` config directory.
The repo itself is published as `yubi-gate`; the two names refer to the same
thing.

## Quick start (local)

```bash
git clone https://github.com/habib-the-sweet/yubi-gate.git
cd yubi-gate

cp config.yaml.example config.yaml
cp .env.example .env

### Edit .env:
###   SESSION_SECRET=$(openssl rand -hex 32)
###   YUBICO_CLIENT_ID=...
###   YUBICO_SECRET_KEY=...
###   COOKIE_SECURE=0          ### plain HTTP on localhost

docker compose up --build
### → http://127.0.0.1:8000/login
```

`/auth` is the internal endpoint nginx hits via `auth_request`. To verify
behaviour without standing up nginx:

```bash
curl -i -H 'X-Real-IP: 192.168.0.50' http://127.0.0.1:8000/auth   ### → 200
curl -i -H 'X-Real-IP: 8.8.8.8'      http://127.0.0.1:8000/auth   ### → 401
```

## Deploy on a server

The repo ships an idempotent installer in `deploy/`. It installs Docker
Engine + the compose plugin (if missing), syncs the code into
`/opt/yubi-auth`, and brings up the container.

```bash
### 1. push the project to the server
rsync -a --exclude '.git' --exclude '.env' --exclude 'config.yaml' \
    ./ root@server:/root/yubi-gate/

### 2. on the server
ssh root@server
cd /root/yubi-gate
bash deploy/install.sh
```

After the first run:

- fill in Yubico API credentials in `/etc/yubi-auth/yubi-auth.env` and
  `cd /opt/yubi-auth && docker compose restart`,
- edit `/etc/yubi-auth/config.yaml` to add keys / adjust whitelist / change
  TTL — no restart needed.

## Wire nginx

`deploy/nginx.conf.example` is a complete server block:

```bash
cp deploy/nginx.conf.example /etc/nginx/sites-available/yubi.conf
ln -s /etc/nginx/sites-available/yubi.conf /etc/nginx/sites-enabled/
nginx -t && systemctl reload nginx
```

The container exposes `127.0.0.1:8000` only — public traffic always goes
through nginx.

## Operations

| Task                          | Command                                                       |
| ----------------------------- | ------------------------------------------------------------- |
| container status              | `docker compose -f /opt/yubi-auth/docker-compose.yml ps`      |
| live logs                     | `docker compose -f /opt/yubi-auth/docker-compose.yml logs -f` |
| restart after editing `.env`  | `cd /opt/yubi-auth && docker compose restart`                 |
| add / disable / revoke a key  | edit `config.yaml` (no restart)                               |
| change session TTL            | edit `session.ttl_seconds` in `config.yaml` (no restart)      |
| revoke all sessions           | rotate `SESSION_SECRET`, `docker compose restart`             |
| update code                   | re-run `bash deploy/install.sh`                               |
| health check                  | `curl http://127.0.0.1:8000/healthz`                          |

## Security model

What this gate buys you:

- Single-use OTPs — Yubico cloud tracks counters server-side, replays fail.
- Forged-cookie resistance — HMAC-SHA256 over the session secret.
- UA-binding — a leaked cookie used from a different client is rejected.
- Rate limit on the login form (configured in the nginx sample).
- Container blast radius is small: non-root, read-only, no caps, loopback only.

Known limits — be aware:

- YubiKey OTP is **not** phishing-resistant the way WebAuthn is. A
  convincing fake-domain prompt can capture and immediately replay an OTP.
  Treat this gate as a strong gate against drive-by traffic, not as a
  substitute for FIDO2/WebAuthn for high-value targets.
- Sessions are stateless. `/logout` clears the cookie only on that browser.
  To kill all sessions globally, rotate `SESSION_SECRET` and restart.
- The IP whitelist is checked from `X-Real-IP` set by nginx (`$remote_addr`).
  Spoofing via `X-Forwarded-For` does not work in this configuration. If
  you put another proxy in front, configure `set_real_ip_from` accordingly.
- The session secret on disk is enough to forge any cookie — root on the
  host means full bypass. Keep root access restricted.

## License

MIT.
