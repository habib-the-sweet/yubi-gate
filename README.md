# yubi-auth

Tiny YubiKey gate for nginx. Sits in front of an upstream site and either:

* lets the request through if the client IP matches the **whitelist**, or
* shows a minimalistic page asking the user to **Enter your YubiKey**, validates the
  OTP through the Yubico cloud, sets an HMAC‑signed session cookie, and only then
  proxies the request to the upstream.

Designed to be wired into nginx via [`auth_request`](https://nginx.org/en/docs/http/ngx_http_auth_request_module.html).

```
client ──► nginx ──► auth_request /_auth ──► yubi-auth (127.0.0.1:8000) /auth
                                              ├ IP in whitelist          → 200
                                              ├ valid session cookie     → 200
                                              └ otherwise                → 401
                ▲                              │
                └─────── on 401: 302 → /_auth/login?next=$request_uri ───┘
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

Edits are picked up automatically (file mtime is checked on every request) — no
restart required when adding/removing keys.

Secrets (`SESSION_SECRET`, Yubico API credentials) live in a separate `.env`
file outside the repo.

## Local development

```bash
python3 -m venv venv
source venv/bin/activate
pip install -r requirements.txt

cp config.yaml.example config.yaml
cp .env.example .env
# fill SESSION_SECRET / YUBICO_CLIENT_ID / YUBICO_SECRET_KEY in .env
# set CONFIG_PATH=config.yaml and COOKIE_SECURE=0 for plain-HTTP localhost

set -a; source .env; set +a
python app.py
# → http://127.0.0.1:8000/login
```

## Deploy on 192.168.0.20

The repo contains a complete installer in `deploy/`.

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

* create the `yubiauth` system user,
* sync the code into `/opt/yubi-auth`, build a venv, install requirements,
* generate `/etc/yubi-auth/yubi-auth.env` (with a fresh `SESSION_SECRET`) and
  `/etc/yubi-auth/config.yaml` from the examples,
* register and start `yubi-auth.service`.

After the first run:

```bash
# fill in Yubico API credentials
vim /etc/yubi-auth/yubi-auth.env
systemctl restart yubi-auth

# add/remove keys and whitelist any time, no restart needed
vim /etc/yubi-auth/config.yaml
```

## Wire nginx

Use `deploy/nginx.conf.example` as a starting point:

```bash
cp deploy/nginx.conf.example /etc/nginx/sites-available/mamba.conf
ln -s /etc/nginx/sites-available/mamba.conf /etc/nginx/sites-enabled/
nginx -t && systemctl reload nginx
```

Verify:

```bash
# whitelisted client → straight through
curl -I http://192.168.0.20/

# external client → 302 to /_auth/login
curl -I -H 'X-Forwarded-For: 8.8.8.8' http://192.168.0.20/
```

## Operations

| Task                          | Command                                          |
| ----------------------------- | ------------------------------------------------ |
| service status                | `systemctl status yubi-auth`                     |
| live logs                     | `journalctl -u yubi-auth -f`                     |
| reload after editing `.env`   | `systemctl restart yubi-auth`                    |
| add/disable a key             | edit `/etc/yubi-auth/config.yaml` (no restart)   |
| revoke all sessions           | rotate `SESSION_SECRET` in env, restart service  |
| health check                  | `curl http://127.0.0.1:8000/healthz`             |

## Security notes

* Session is a stateless HMAC token (`public_id|exp|HMAC-SHA256`). Rotating
  `SESSION_SECRET` invalidates every issued cookie immediately.
* OTP validation goes to `api.yubico.com` (replay protection is on Yubico’s
  side). For air-gapped setups you can point `Yubico(...)` at a self-hosted
  `yubikey-val`.
* `auth_request` is GET-only and forwards the cookie; uploads/streams are not
  buffered through the auth service.
* The login page itself has no JS, no third-party assets, and no input outside
  the OTP field — minimises phishing/UI-redress risk.
