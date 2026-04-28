"""YubiKey auth gate for nginx auth_request.

Endpoints (mounted by nginx under /_auth/):
    GET  /auth        — internal check for `auth_request`. 200 if ok, 401 otherwise.
    GET  /login       — login page with the OTP field.
    POST /login       — verifies OTP via Yubico cloud, sets HMAC session cookie.
    GET  /logout      — clears the session cookie.
    GET  /healthz     — liveness probe.

Session cookie format (HMAC-signed, stateless):
    public_id | exp | ua_hash | sig
where `ua_hash` is HMAC(SECRET, "ua:" + User-Agent)[:16] — binds the cookie to
the browser that obtained it, so a stolen cookie used from a different
client (different UA string) is rejected.
"""

from __future__ import annotations

import hashlib
import hmac
import ipaddress
import logging
import os
import threading
import time
from pathlib import Path
from typing import Any

import yaml
from flask import (
    Flask,
    make_response,
    redirect,
    render_template,
    request,
)
from yubico_client import Yubico
from yubico_client.yubico_exceptions import YubicoError

### ── configuration ──────────────────────────────────────────────────────────────

CONFIG_PATH = Path(os.environ.get("CONFIG_PATH", "config.yaml")).expanduser().resolve()

SESSION_SECRET = os.environ["SESSION_SECRET"].encode()
YUBICO_CLIENT_ID = os.environ["YUBICO_CLIENT_ID"]
YUBICO_SECRET_KEY = os.environ["YUBICO_SECRET_KEY"]

COOKIE_NAME = os.environ.get("COOKIE_NAME", "yubi_session")
COOKIE_SECURE = os.environ.get("COOKIE_SECURE", "1") == "1"

### Fallback TTL — used only if config.yaml has no `session.ttl_seconds`.
DEFAULT_SESSION_TTL = int(os.environ.get("SESSION_TTL", str(12 * 3600)))

### ── app & yubico client ────────────────────────────────────────────────────────

app = Flask(__name__)
log = logging.getLogger("yubi-auth")

_yubi = Yubico(YUBICO_CLIENT_ID, YUBICO_SECRET_KEY)

### ── config loader (hot reload on mtime change) ────────────────────────────────

_config_lock = threading.Lock()
_config_state: dict[str, Any] = {
    "mtime": 0.0,
    "data": {"whitelist": [], "keys": {}, "session_ttl": DEFAULT_SESSION_TTL},
}


def load_config() -> dict[str, Any]:
    """Read config.yaml, cached by mtime so edits are picked up without restart."""
    with _config_lock:
        try:
            mtime = CONFIG_PATH.stat().st_mtime
        except FileNotFoundError:
            log.warning("config not found at %s", CONFIG_PATH)
            return _config_state["data"]

        if mtime == _config_state["mtime"]:
            return _config_state["data"]

        raw = yaml.safe_load(CONFIG_PATH.read_text()) or {}

        whitelist: list[ipaddress._BaseNetwork] = []
        for net in raw.get("whitelist") or []:
            try:
                whitelist.append(ipaddress.ip_network(str(net), strict=False))
            except ValueError:
                log.warning("ignoring invalid whitelist entry: %r", net)

        keys: dict[str, dict[str, Any]] = {}
        for entry in raw.get("keys") or []:
            pid = (entry.get("public_id") or "").strip().lower()
            if not pid:
                continue
            keys[pid] = {
                "comment": entry.get("comment", ""),
                "enabled": bool(entry.get("enabled", True)),
            }

        session_cfg = raw.get("session") or {}
        try:
            ttl = int(session_cfg.get("ttl_seconds", DEFAULT_SESSION_TTL))
            if ttl < 60:
                raise ValueError("ttl_seconds must be at least 60")
        except (TypeError, ValueError) as exc:
            log.warning("invalid session.ttl_seconds (%s); using fallback", exc)
            ttl = DEFAULT_SESSION_TTL

        _config_state["mtime"] = mtime
        _config_state["data"] = {
            "whitelist": whitelist,
            "keys": keys,
            "session_ttl": ttl,
        }
        log.info(
            "config reloaded: %d keys, %d whitelist entries, ttl=%ds",
            len(keys),
            len(whitelist),
            ttl,
        )
        return _config_state["data"]


### ── session token (signed cookie, no DB) ──────────────────────────────────────


def _sign(payload: bytes) -> str:
    return hmac.new(SESSION_SECRET, payload, hashlib.sha256).hexdigest()


def _ua_fingerprint(user_agent: str) -> str:
    """Per-secret hash of the UA string. Truncated to keep cookies small."""
    return hmac.new(SESSION_SECRET, b"ua:" + user_agent.encode("utf-8", "replace"), hashlib.sha256).hexdigest()[:16]


def make_token(public_id: str, user_agent: str, ttl: int) -> str:
    exp = int(time.time()) + ttl
    ua_h = _ua_fingerprint(user_agent)
    payload = f"{public_id}|{exp}|{ua_h}"
    return f"{payload}|{_sign(payload.encode())}"


def verify_token(token: str, user_agent: str) -> str | None:
    try:
        public_id, exp, ua_h, sig = token.rsplit("|", 3)
    except ValueError:
        return None
    if not hmac.compare_digest(_sign(f"{public_id}|{exp}|{ua_h}".encode()), sig):
        return None
    if not hmac.compare_digest(_ua_fingerprint(user_agent), ua_h):
        return None
    try:
        if int(exp) <= time.time():
            return None
    except ValueError:
        return None
    return public_id


### ── helpers ───────────────────────────────────────────────────────────────────


def client_ip() -> str:
    return request.headers.get("X-Real-IP") or (request.remote_addr or "")


def client_ua() -> str:
    return request.headers.get("User-Agent", "")


def ip_whitelisted(ip: str) -> bool:
    try:
        addr = ipaddress.ip_address(ip)
    except ValueError:
        return False
    return any(addr in net for net in load_config()["whitelist"])


def safe_next(url: str) -> str:
    """Only allow same-origin paths to avoid open redirect."""
    if not url or not url.startswith("/") or url.startswith("//"):
        return "/"
    return url


### ── routes ────────────────────────────────────────────────────────────────────


@app.route("/auth")
def auth():
    """Subrequest target for nginx `auth_request`."""
    if ip_whitelisted(client_ip()):
        return "", 200
    token = request.cookies.get(COOKIE_NAME)
    if token and verify_token(token, client_ua()):
        return "", 200
    return "", 401


@app.route("/login", methods=["GET", "POST"])
def login():
    next_url = safe_next(request.args.get("next", "/"))
    error: str | None = None

    if request.method == "POST":
        otp = (request.form.get("otp") or "").strip()
        if len(otp) < 32 or len(otp) > 48 or not otp.isalpha():
            error = "Invalid OTP"
        else:
            public_id = otp[:-32].lower()
            cfg = load_config()
            entry = cfg["keys"].get(public_id)
            if not entry or not entry["enabled"]:
                log.warning("rejected unknown/disabled key %s from %s", public_id, client_ip())
                error = "Key is not authorized"
            else:
                try:
                    if _yubi.verify(otp):
                        ttl = cfg["session_ttl"]
                        log.info(
                            "login ok: %s (%s) from %s ttl=%ds",
                            public_id,
                            entry["comment"],
                            client_ip(),
                            ttl,
                        )
                        token = make_token(public_id, client_ua(), ttl)
                        resp = make_response(redirect(next_url))
                        resp.set_cookie(
                            COOKIE_NAME,
                            token,
                            max_age=ttl,
                            httponly=True,
                            secure=COOKIE_SECURE,
                            samesite="Lax",
                            path="/",
                        )
                        return resp
                    error = "Verification failed"
                except YubicoError as exc:
                    log.warning("yubico error: %s", exc)
                    error = "Verification error"

    return render_template("login.html", error=error)


@app.route("/logout")
def logout():
    resp = make_response(redirect("/"))
    resp.delete_cookie(COOKIE_NAME, path="/")
    return resp


@app.route("/healthz")
def healthz():
    cfg = load_config()
    return {"ok": True, "keys": len(cfg["keys"]), "ttl": cfg["session_ttl"]}


### ── entrypoint ────────────────────────────────────────────────────────────────


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
    load_config()
    app.run(host="127.0.0.1", port=int(os.environ.get("PORT", 8000)), debug=False)
