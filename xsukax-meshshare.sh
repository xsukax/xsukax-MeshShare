#!/usr/bin/env bash
# xsukax MeshShare - single-file installer/uninstaller.
# The deployed application provides all runtime configuration through its web GUI.
set -Eeuo pipefail
IFS=$'\n\t'

readonly TOOL_VERSION="3.0.1"
readonly PRODUCT_NAME="xsukax MeshShare"
readonly SERVICE_NAME="meshshare.service"
readonly APP_USER="meshshare"
readonly APP_GROUP="meshshare"
readonly APP_ROOT="/opt/meshshare"
readonly ETC_DIR="/etc/meshshare"
readonly DATA_DIR="/var/lib/meshshare"
readonly SECRETS_DIR="$DATA_DIR/secrets"
readonly SETTINGS_PATH="$DATA_DIR/settings.json"
readonly CONFIG_PATH="$ETC_DIR/config.json"
readonly UNIT_PATH="/etc/systemd/system/$SERVICE_NAME"
readonly CTL_PATH="/usr/local/sbin/xsukax-meshshare"
readonly LEGACY_CTL_PATH="/usr/local/sbin/meshsharectl"
readonly PORT="6776"
readonly LOG_TAG="xsukax-meshshare"

log()  { printf '[%s] %s\n' "$LOG_TAG" "$*" >&2; }
warn() { printf '[%s] WARNING: %s\n' "$LOG_TAG" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$LOG_TAG" "$*" >&2; exit 1; }
trap 'die "Command failed at line $LINENO."' ERR

usage() {
  cat <<EOF
$PRODUCT_NAME installer

Usage:
  sudo ./meshshare.sh install
  sudo ./meshshare.sh uninstall
  ./meshshare.sh help

The command line intentionally provides installation and complete uninstallation
only. After installation, open the web interface on port $PORT to configure the
node role, public-server URL (servers only), public-server enrollment,
file acceptance, cache limits, and all other application settings.

Re-running "install" safely updates the deployed application without replacing
its identity, password, files, downloads, database, or GUI settings.

WARNING: "uninstall" completely deletes the application and all MeshShare data.
EOF
}

require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Run this command as root (sudo)."
}

require_systemd() {
  command -v systemctl >/dev/null 2>&1 || die "systemd is required."
  [[ -d /run/systemd/system ]] || die "This host is not running systemd."
}

command_exists() { command -v "$1" >/dev/null 2>&1; }

install_packages() {
  log "Installing operating-system dependencies..."
  if command_exists apt-get; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y python3 python3-venv python3-pip python3-dev build-essential libffi-dev ca-certificates curl
  elif command_exists dnf; then
    dnf install -y python3 python3-pip python3-devel gcc libffi-devel ca-certificates curl
  elif command_exists yum; then
    yum install -y python3 python3-pip python3-devel gcc libffi-devel ca-certificates curl
  elif command_exists zypper; then
    zypper --non-interactive install python3 python3-pip python3-devel gcc libffi-devel ca-certificates curl
  elif command_exists pacman; then
    pacman -Sy --noconfirm python python-pip base-devel libffi ca-certificates curl
  else
    die "Unsupported package manager. Install Python 3.10+, venv, pip, a C compiler, libffi headers, CA certificates, and curl."
  fi
}

check_python() {
  python3 - <<'PY'
import sys
if sys.version_info < (3, 10):
    raise SystemExit("Python 3.10 or newer is required")
PY
}

ensure_service_account() {
  getent group "$APP_GROUP" >/dev/null 2>&1 || groupadd --system "$APP_GROUP"
  if ! id "$APP_USER" >/dev/null 2>&1; then
    useradd --system --gid "$APP_GROUP" --home-dir "$DATA_DIR" --shell /usr/sbin/nologin "$APP_USER"
  fi
}

random_token() {
  python3 - "$1" <<'PY'
import secrets, sys
print(secrets.token_urlsafe(int(sys.argv[1])))
PY
}

write_if_missing() {
  local path="$1" mode="$2" content="$3"
  if [[ ! -e "$path" ]]; then
    printf '%s\n' "$content" >"$path"
    chmod "$mode" "$path"
  fi
}

migrate_legacy_identity() {
  # Version 1 stored some identity files in /etc/meshshare. Preserve them when
  # upgrading, but move writable application secrets into the protected data area.
  local item
  for item in node_id node_private.pem node_public.pem mesh.secret; do
    if [[ -f "$ETC_DIR/$item" && ! -f "$SECRETS_DIR/$item" ]]; then
      cp -a "$ETC_DIR/$item" "$SECRETS_DIR/$item"
    fi
  done
}

initialize_state() {
  mkdir -p "$APP_ROOT" "$ETC_DIR" "$DATA_DIR" "$SECRETS_DIR" \
    "$DATA_DIR/Shared" "$DATA_DIR/Downloads" "$DATA_DIR/Cache" "$DATA_DIR/tmp"

  migrate_legacy_identity

  write_if_missing "$SECRETS_DIR/node_id" 0600 "$(python3 - <<'PY'
import uuid
print(uuid.uuid4())
PY
)"
  write_if_missing "$SECRETS_DIR/mesh.secret" 0600 "$(random_token 48)"
  write_if_missing "$SECRETS_DIR/session.secret" 0600 "$(random_token 48)"

  if [[ ! -f "$SECRETS_DIR/password.hash" && ! -f "$SECRETS_DIR/setup.token" ]]; then
    write_if_missing "$SECRETS_DIR/setup.token" 0600 "$(random_token 32)"
  fi

  if [[ ! -f "$SETTINGS_PATH" ]]; then
    cat >"$SETTINGS_PATH" <<'JSON'
{
  "allow_private_peer_urls": false,
  "allow_url_join": true,
  "auto_accept": true,
  "bootstrap_servers": [],
  "max_cache_gb": 100,
  "max_upload_mb": 2048,
  "peer_ttl_seconds": 180,
  "public_url": "",
  "replication_factor": 2,
  "role": "client",
  "sync_interval_seconds": 30
}
JSON
  fi

  # Immutable path configuration. Runtime/user choices live in settings.json.
  cat >"$CONFIG_PATH" <<JSON
{
  "data_dir": "$DATA_DIR",
  "settings_path": "$SETTINGS_PATH",
  "node_id_path": "$SECRETS_DIR/node_id",
  "private_key_path": "$SECRETS_DIR/node_private.pem",
  "public_key_path": "$SECRETS_DIR/node_public.pem",
  "mesh_secret_path": "$SECRETS_DIR/mesh.secret",
  "password_hash_path": "$SECRETS_DIR/password.hash",
  "session_secret_path": "$SECRETS_DIR/session.secret",
  "setup_token_path": "$SECRETS_DIR/setup.token"
}
JSON

  # TLS is intentionally not managed by this application. Remove obsolete
  # generated material from a failed/older installation so it cannot be reused.
  rm -f "$ETC_DIR/tls.crt" "$ETC_DIR/tls.key"
}

write_requirements() {
  cat >"$APP_ROOT/requirements.in" <<'REQ'
fastapi>=0.115,<1
uvicorn[standard]>=0.30,<1
httpx>=0.27,<1
python-multipart>=0.0.12,<1
argon2-cffi>=23,<26
cryptography>=43,<47
itsdangerous>=2.2,<3
REQ
}

write_python_app() {
  cat >"$APP_ROOT/app.py" <<'PYAPP'
from __future__ import annotations

import asyncio
import base64
import contextlib
import hashlib
import hmac
import html
import ipaddress
import json
import logging
import os
import re
import secrets
import shutil
import socket
import sqlite3
import time
import uuid
from pathlib import Path
from typing import Any, AsyncIterator
from urllib.parse import urlparse

import httpx
from argon2 import PasswordHasher
from argon2.exceptions import VerifyMismatchError
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from fastapi import FastAPI, File, Form, HTTPException, Request, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, RedirectResponse, Response
from starlette.middleware.sessions import SessionMiddleware

APP_NAME = "xsukax MeshShare"
APP_VERSION = "3.0.1"
CONFIG_PATH = Path(os.environ.get("MESHSHARE_CONFIG", "/etc/meshshare/config.json"))
LOG = logging.getLogger("xsukax.meshshare")
logging.basicConfig(
    level=os.environ.get("MESHSHARE_LOG_LEVEL", "INFO"),
    format="%(asctime)s %(levelname)s %(message)s",
)
PH = PasswordHasher(time_cost=3, memory_cost=65536, parallelism=2, hash_len=32, salt_len=16)
SAFE_SEGMENT = re.compile(r"[^A-Za-z0-9._ -]+")
MAX_SKEW = 300


def load_json(path: Path, default: Any) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (FileNotFoundError, json.JSONDecodeError):
        return default


def atomic_write(path: Path, data: str, mode: int = 0o600) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(data, encoding="utf-8")
    os.chmod(tmp, mode)
    os.replace(tmp, path)


BASE_CONFIG = load_json(CONFIG_PATH, {})
DATA_DIR = Path(BASE_CONFIG.get("data_dir", "/var/lib/meshshare"))
SETTINGS_PATH = Path(BASE_CONFIG.get("settings_path", DATA_DIR / "settings.json"))
DB_PATH = DATA_DIR / "meshshare.db"
SHARED_DIR = DATA_DIR / "Shared"
DOWNLOAD_DIR = DATA_DIR / "Downloads"
CACHE_DIR = DATA_DIR / "Cache"
TMP_DIR = DATA_DIR / "tmp"
NODE_ID_PATH = Path(BASE_CONFIG.get("node_id_path", DATA_DIR / "secrets/node_id"))
PRIVATE_KEY_PATH = Path(BASE_CONFIG.get("private_key_path", DATA_DIR / "secrets/node_private.pem"))
PUBLIC_KEY_PATH = Path(BASE_CONFIG.get("public_key_path", DATA_DIR / "secrets/node_public.pem"))
MESH_SECRET_PATH = Path(BASE_CONFIG.get("mesh_secret_path", DATA_DIR / "secrets/mesh.secret"))
PASSWORD_HASH_PATH = Path(BASE_CONFIG.get("password_hash_path", DATA_DIR / "secrets/password.hash"))
SESSION_SECRET_PATH = Path(BASE_CONFIG.get("session_secret_path", DATA_DIR / "secrets/session.secret"))
SETUP_TOKEN_PATH = Path(BASE_CONFIG.get("setup_token_path", DATA_DIR / "secrets/setup.token"))

DEFAULT_SETTINGS: dict[str, Any] = {
    "role": "client",
    "public_url": "",
    "bootstrap_servers": [],
    "allow_private_peer_urls": False,
    "allow_url_join": True,
    "replication_factor": 2,
    "max_upload_mb": 2048,
    "max_cache_gb": 100,
    "auto_accept": True,
    "sync_interval_seconds": 30,
    "peer_ttl_seconds": 180,
}
SETTINGS: dict[str, Any] = {**DEFAULT_SETTINGS, **load_json(SETTINGS_PATH, {})}
SETTINGS_LOCK = asyncio.Lock()


def cfg(key: str, default: Any = None) -> Any:
    return SETTINGS.get(key, DEFAULT_SETTINGS.get(key, default))


def save_settings(updates: dict[str, Any]) -> None:
    SETTINGS.update(updates)
    atomic_write(SETTINGS_PATH, json.dumps(SETTINGS, indent=2, sort_keys=True) + "\n", 0o600)


def sanitize_segment(value: str, fallback: str = "Uncategorized") -> str:
    value = SAFE_SEGMENT.sub("_", value.strip()).strip(" .")
    return value[:120] or fallback


def now() -> int:
    return int(time.time())


def db() -> sqlite3.Connection:
    conn = sqlite3.connect(DB_PATH, timeout=30, isolation_level=None)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA foreign_keys=ON")
    conn.execute("PRAGMA busy_timeout=30000")
    return conn


def init_db() -> None:
    for path in (DATA_DIR, SHARED_DIR, DOWNLOAD_DIR, CACHE_DIR, TMP_DIR):
        path.mkdir(parents=True, exist_ok=True)
    with db() as conn:
        conn.executescript("""
        CREATE TABLE IF NOT EXISTS peers(
          node_id TEXT PRIMARY KEY, name TEXT NOT NULL, role TEXT NOT NULL,
          public_url TEXT, public_key TEXT, last_seen INTEGER NOT NULL,
          origin_server TEXT, metadata_json TEXT NOT NULL DEFAULT '{}'
        );
        CREATE TABLE IF NOT EXISTS files(
          file_id TEXT PRIMARY KEY, owner_id TEXT NOT NULL, owner_name TEXT NOT NULL,
          filename TEXT NOT NULL, category TEXT NOT NULL, size INTEGER NOT NULL,
          sha256 TEXT NOT NULL, sources_json TEXT NOT NULL DEFAULT '[]',
          updated_at INTEGER NOT NULL, event_id TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS local_files(
          file_id TEXT PRIMARY KEY, path TEXT NOT NULL, kind TEXT NOT NULL,
          owner_id TEXT NOT NULL, category TEXT NOT NULL, size INTEGER NOT NULL,
          sha256 TEXT NOT NULL, created_at INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS seen_events(event_id TEXT PRIMARY KEY, seen_at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS seen_nonces(nonce TEXT PRIMARY KEY, seen_at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS file_actions(
          file_id TEXT PRIMARY KEY, state TEXT NOT NULL DEFAULT 'pending',
          downloaded_path TEXT NOT NULL DEFAULT '', error_text TEXT NOT NULL DEFAULT '',
          updated_at INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_peers_seen ON peers(last_seen);
        CREATE INDEX IF NOT EXISTS idx_files_owner ON files(owner_id, category);
        CREATE INDEX IF NOT EXISTS idx_file_actions_state ON file_actions(state);
        """)
        conn.execute(
            "INSERT OR IGNORE INTO file_actions(file_id,state,downloaded_path,error_text,updated_at) "
            "SELECT file_id,CASE WHEN owner_id=? THEN 'local' ELSE 'pending' END,'','',? FROM files",
            (NODE_ID if 'NODE_ID' in globals() else '', now()),
        )
        conn.execute("UPDATE file_actions SET state='pending',error_text='Interrupted by service restart' WHERE state='downloading'")


def ensure_identity() -> None:
    if not NODE_ID_PATH.exists():
        atomic_write(NODE_ID_PATH, str(uuid.uuid4()) + "\n")
    if not PRIVATE_KEY_PATH.exists():
        key = Ed25519PrivateKey.generate()
        private = key.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        )
        public = key.public_key().public_bytes(
            serialization.Encoding.PEM,
            serialization.PublicFormat.SubjectPublicKeyInfo,
        )
        PRIVATE_KEY_PATH.write_bytes(private)
        PUBLIC_KEY_PATH.write_bytes(public)
        os.chmod(PRIVATE_KEY_PATH, 0o600)
        os.chmod(PUBLIC_KEY_PATH, 0o644)
    if not MESH_SECRET_PATH.exists():
        atomic_write(MESH_SECRET_PATH, secrets.token_urlsafe(48) + "\n")
    if not SESSION_SECRET_PATH.exists():
        atomic_write(SESSION_SECRET_PATH, secrets.token_urlsafe(48) + "\n")


ensure_identity()
NODE_ID = NODE_ID_PATH.read_text(encoding="utf-8").strip()
PRIVATE_KEY = serialization.load_pem_private_key(PRIVATE_KEY_PATH.read_bytes(), password=None)
assert isinstance(PRIVATE_KEY, Ed25519PrivateKey)
PUBLIC_RAW = PRIVATE_KEY.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
PUBLIC_B64 = base64.urlsafe_b64encode(PUBLIC_RAW).decode().rstrip("=")
SESSION_SECRET = SESSION_SECRET_PATH.read_text(encoding="utf-8").strip()
LOGIN_ATTEMPTS: dict[str, list[int]] = {}
JOIN_ATTEMPTS: dict[str, list[int]] = {}
DOWNLOAD_TASKS: dict[str, asyncio.Task[None]] = {}

app = FastAPI(title=APP_NAME, version=APP_VERSION, docs_url=None, redoc_url=None)
app.add_middleware(
    SessionMiddleware,
    secret_key=SESSION_SECRET,
    same_site="strict",
    https_only=False,
    max_age=8 * 3600,
)


@app.middleware("http")
async def prevent_stale_gui_cache(request: Request, call_next):
    response = await call_next(request)
    response.headers["X-MeshShare-Version"] = APP_VERSION
    content_type = response.headers.get("content-type", "").lower()
    if "text/html" in content_type:
        response.headers["Cache-Control"] = "no-store, no-cache, must-revalidate, max-age=0"
        response.headers["Pragma"] = "no-cache"
        response.headers["Expires"] = "0"
        response.headers["CDN-Cache-Control"] = "no-store"
    return response


def node_label(node_id: str = NODE_ID) -> str:
    return f"Node-{node_id[:8]}"


def mesh_secret() -> bytes:
    return MESH_SECRET_PATH.read_text(encoding="utf-8").strip().encode()


def network_id() -> str:
    return hashlib.sha256(mesh_secret()).hexdigest()[:32]


def key_b64_decode(value: str) -> bytes:
    return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))


def canonical(network: str, node: str, ts: str, nonce: str, method: str, path: str, body_hash: str, pub: str) -> bytes:
    return "\n".join((network, node, ts, nonce, method.upper(), path, body_hash, pub)).encode()


def signed_headers(method: str, path: str, body_hash: str) -> dict[str, str]:
    ts, nonce, network = str(now()), secrets.token_urlsafe(18), network_id()
    msg = canonical(network, NODE_ID, ts, nonce, method, path, body_hash, PUBLIC_B64)
    signature = base64.urlsafe_b64encode(PRIVATE_KEY.sign(msg)).decode().rstrip("=")
    mac = base64.urlsafe_b64encode(hmac.new(mesh_secret(), msg, hashlib.sha256).digest()).decode().rstrip("=")
    return {
        "X-Mesh-Network": network,
        "X-Mesh-Node": NODE_ID,
        "X-Mesh-Time": ts,
        "X-Mesh-Nonce": nonce,
        "X-Mesh-Pub": PUBLIC_B64,
        "X-Mesh-Signature": signature,
        "X-Mesh-HMAC": mac,
        "X-Mesh-Body-SHA256": body_hash,
    }


async def verify_mesh_request(request: Request, streamed: bool = False) -> str:
    network = request.headers.get("X-Mesh-Network", "")
    node = request.headers.get("X-Mesh-Node", "")
    ts = request.headers.get("X-Mesh-Time", "")
    nonce = request.headers.get("X-Mesh-Nonce", "")
    pub = request.headers.get("X-Mesh-Pub", "")
    signature = request.headers.get("X-Mesh-Signature", "")
    mac = request.headers.get("X-Mesh-HMAC", "")
    claimed_hash = request.headers.get("X-Mesh-Body-SHA256", "")
    if not all((network, node, ts, nonce, pub, signature, mac, claimed_hash)):
        raise HTTPException(401, "Missing mesh authentication headers")
    if not hmac.compare_digest(network, network_id()):
        raise HTTPException(401, "Wrong mesh network")
    try:
        timestamp = int(ts)
    except ValueError as exc:
        raise HTTPException(401, "Invalid timestamp") from exc
    if abs(now() - timestamp) > MAX_SKEW:
        raise HTTPException(401, "Expired request")
    if not streamed:
        actual = hashlib.sha256(await request.body()).hexdigest()
        if not hmac.compare_digest(actual, claimed_hash):
            raise HTTPException(401, "Body hash mismatch")
    msg = canonical(network, node, ts, nonce, request.method, request.url.path, claimed_hash, pub)
    expected_mac = base64.urlsafe_b64encode(hmac.new(mesh_secret(), msg, hashlib.sha256).digest()).decode().rstrip("=")
    if not hmac.compare_digest(expected_mac, mac):
        raise HTTPException(401, "Invalid network secret")
    try:
        Ed25519PublicKey.from_public_bytes(key_b64_decode(pub)).verify(key_b64_decode(signature), msg)
    except Exception as exc:
        raise HTTPException(401, "Invalid node signature") from exc
    with db() as conn:
        row = conn.execute("SELECT public_key FROM peers WHERE node_id=?", (node,)).fetchone()
        if row and row["public_key"] and row["public_key"] != pub:
            raise HTTPException(401, "Node key changed")
        try:
            conn.execute("INSERT INTO seen_nonces(nonce,seen_at) VALUES(?,?)", (nonce, now()))
        except sqlite3.IntegrityError as exc:
            raise HTTPException(401, "Replayed request") from exc
    return node


def local_info() -> dict[str, Any]:
    role = str(cfg("role", "client"))
    return {
        "node_id": NODE_ID,
        "name": node_label(),
        "role": role,
        "public_url": str(cfg("public_url", "")) if role == "server" else "",
        "public_key": PUBLIC_B64,
        "version": APP_VERSION,
    }


def upsert_peer(info: dict[str, Any], origin: str = "") -> None:
    if not info.get("node_id") or info.get("node_id") == NODE_ID:
        return
    node = str(info["node_id"])
    with db() as conn:
        existing = conn.execute("SELECT public_key FROM peers WHERE node_id=?", (node,)).fetchone()
        if existing and existing["public_key"] and info.get("public_key") and existing["public_key"] != info["public_key"]:
            LOG.warning("Rejected key change for node %s", node)
            return
        conn.execute("""
          INSERT INTO peers(node_id,name,role,public_url,public_key,last_seen,origin_server,metadata_json)
          VALUES(?,?,?,?,?,?,?,?)
          ON CONFLICT(node_id) DO UPDATE SET name=excluded.name, role=excluded.role,
            public_url=COALESCE(NULLIF(excluded.public_url,''),peers.public_url),
            public_key=COALESCE(NULLIF(excluded.public_key,''),peers.public_key),
            last_seen=MAX(peers.last_seen,excluded.last_seen), origin_server=excluded.origin_server,
            metadata_json=excluded.metadata_json
        """, (
            node,
            node_label(node),
            str(info.get("role", "client")),
            str(info.get("public_url", "")),
            str(info.get("public_key", "")),
            int(info.get("last_seen", now())),
            origin,
            json.dumps(info.get("metadata", {}), separators=(",", ":")),
        ))


def url_is_syntactically_valid(url: str) -> bool:
    try:
        parsed = urlparse(url)
        return bool(
            parsed.scheme in {"http", "https"}
            and parsed.hostname
            and not parsed.username
            and not parsed.password
            and not parsed.query
            and not parsed.fragment
        )
    except Exception:
        return False


def host_is_non_public(hostname: str) -> bool:
    try:
        ip = ipaddress.ip_address(hostname)
    except ValueError:
        return False
    return bool(ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_reserved or ip.is_multicast)


def peer_url_is_safe(url: str) -> bool:
    if not url_is_syntactically_valid(url):
        return False
    parsed = urlparse(url)
    if cfg("allow_private_peer_urls", False):
        return True
    return not host_is_non_public(parsed.hostname or "")


async def assert_resolved_peer_allowed(url: str) -> None:
    if not peer_url_is_safe(url):
        raise ValueError("Unsafe or invalid peer URL")
    if cfg("allow_private_peer_urls", False):
        return
    parsed = urlparse(url)
    infos = await asyncio.get_running_loop().run_in_executor(
        None,
        socket.getaddrinfo,
        parsed.hostname,
        parsed.port or (443 if parsed.scheme == "https" else 80),
        0,
        socket.SOCK_STREAM,
    )
    for info in infos:
        if host_is_non_public(info[4][0]):
            raise ValueError("Peer DNS resolves to a private or reserved address")


def normalize_sources(value: list[dict[str, Any]]) -> list[dict[str, str]]:
    output: dict[str, dict[str, str]] = {}
    for item in value:
        node = str(item.get("node_id", ""))
        url = str(item.get("url", "")).rstrip("/")
        kind = str(item.get("kind", "cache"))
        if not (node and url and peer_url_is_safe(url)):
            continue
        expected = str(cfg("public_url", "")).rstrip("/") if node == NODE_ID else ""
        if node != NODE_ID:
            with db() as conn:
                row = conn.execute("SELECT public_url FROM peers WHERE node_id=?", (node,)).fetchone()
            expected = str(row["public_url"] if row else "").rstrip("/")
        if expected and hmac.compare_digest(expected, url):
            output[f"{node}|{url}"] = {"node_id": node, "url": url, "kind": kind}
    return list(output.values())


def upsert_file(announcement: dict[str, Any]) -> bool:
    required = ("file_id", "owner_id", "filename", "category", "size", "sha256", "event_id")
    if any(key not in announcement for key in required):
        raise ValueError("Incomplete announcement")
    file_id = str(announcement["file_id"])
    if not re.fullmatch(r"[0-9a-f-]{32,64}", file_id):
        raise ValueError("Invalid file id")
    owner_id = str(announcement["owner_id"])
    sources = normalize_sources(list(announcement.get("sources", [])))
    event_id = str(announcement["event_id"])
    with db() as conn:
        if conn.execute("SELECT 1 FROM seen_events WHERE event_id=?", (event_id,)).fetchone():
            return False
        conn.execute("INSERT INTO seen_events(event_id,seen_at) VALUES(?,?)", (event_id, now()))
        current = conn.execute("SELECT sources_json FROM files WHERE file_id=?", (file_id,)).fetchone()
        if current:
            sources = normalize_sources(json.loads(current["sources_json"]) + sources)
        conn.execute("""
          INSERT INTO files(file_id,owner_id,owner_name,filename,category,size,sha256,sources_json,updated_at,event_id)
          VALUES(?,?,?,?,?,?,?,?,?,?)
          ON CONFLICT(file_id) DO UPDATE SET owner_name=excluded.owner_name,
            filename=excluded.filename, category=excluded.category, size=excluded.size,
            sha256=excluded.sha256, sources_json=excluded.sources_json,
            updated_at=excluded.updated_at, event_id=excluded.event_id
        """, (
            file_id,
            owner_id,
            node_label(owner_id),
            sanitize_segment(str(announcement["filename"]), "file"),
            sanitize_segment(str(announcement["category"])),
            int(announcement["size"]),
            str(announcement["sha256"]),
            json.dumps(sources, separators=(",", ":")),
            int(announcement.get("updated_at", now())),
            event_id,
        ))
        conn.execute(
            "INSERT OR IGNORE INTO file_actions(file_id,state,downloaded_path,error_text,updated_at) VALUES(?,?,?,?,?)",
            (file_id, "local" if owner_id == NODE_ID else "pending", "", "", now()),
        )
    return True


def file_record(file_id: str) -> dict[str, Any] | None:
    with db() as conn:
        row = conn.execute("SELECT * FROM files WHERE file_id=?", (file_id,)).fetchone()
    if not row:
        return None
    result = dict(row)
    result["sources"] = json.loads(result.pop("sources_json"))
    return result


def catalog(since: int = 0) -> list[dict[str, Any]]:
    with db() as conn:
        rows = conn.execute(
            "SELECT * FROM files WHERE updated_at>=? ORDER BY owner_name,category,filename",
            (since,),
        ).fetchall()
    result: list[dict[str, Any]] = []
    for row in rows:
        item = dict(row)
        item["sources"] = json.loads(item.pop("sources_json"))
        result.append(item)
    return result


def file_action(file_id: str) -> dict[str, Any]:
    with db() as conn:
        row = conn.execute("SELECT * FROM file_actions WHERE file_id=?", (file_id,)).fetchone()
    return dict(row) if row else {"file_id": file_id, "state": "pending", "downloaded_path": "", "error_text": "", "updated_at": 0}


def set_file_action(file_id: str, state: str, downloaded_path: str = "", error_text: str = "") -> None:
    if state not in {"pending", "downloading", "accepted", "declined", "local"}:
        raise ValueError("Invalid file action state")
    with db() as conn:
        conn.execute(
            """INSERT INTO file_actions(file_id,state,downloaded_path,error_text,updated_at)
               VALUES(?,?,?,?,?) ON CONFLICT(file_id) DO UPDATE SET
               state=excluded.state, downloaded_path=excluded.downloaded_path,
               error_text=excluded.error_text, updated_at=excluded.updated_at""",
            (file_id, state, downloaded_path, error_text[:500], now()),
        )


def normalize_server_url(url: str) -> str:
    raw = url.strip().rstrip("/")
    if not raw:
        return ""
    try:
        parsed = urlparse(raw)
        scheme = parsed.scheme.lower()
        host = (parsed.hostname or "").lower()
        if not scheme or not host:
            return raw
        if ":" in host and not host.startswith("["):
            host = f"[{host}]"
        port = parsed.port
        authority = host
        if port and not ((scheme == "https" and port == 443) or (scheme == "http" and port == 80)):
            authority = f"{host}:{port}"
        path = parsed.path.rstrip("/")
        return f"{scheme}://{authority}{path}"
    except Exception:
        return raw


def merge_server_urls(values: list[str]) -> list[str]:
    allow_private = bool(cfg("allow_private_peer_urls", False))
    own_public = normalize_server_url(str(cfg("public_url", ""))) if cfg("role") == "server" else ""
    merged: list[str] = []
    seen: set[str] = set()
    for raw in [*list(cfg("bootstrap_servers", [])), *values]:
        url = normalize_server_url(str(raw))
        if not url or url == own_public or url in seen:
            continue
        if not url_is_syntactically_valid(url):
            continue
        parsed = urlparse(url)
        if not allow_private and host_is_non_public(parsed.hostname or ""):
            continue
        seen.add(url)
        merged.append(url)
    if merged != list(cfg("bootstrap_servers", [])):
        save_settings({"bootstrap_servers": merged[:500]})
    return merged[:500]


def known_public_servers() -> list[dict[str, Any]]:
    result: list[dict[str, Any]] = []
    seen: set[str] = set()
    own = local_info()
    if own["role"] == "server" and own.get("public_url"):
        result.append(own)
        seen.add(str(own["public_url"]).rstrip("/"))
    for peer in peer_list(False):
        url = normalize_server_url(str(peer.get("public_url") or ""))
        if peer.get("role") != "server" or not url or url in seen or not peer_url_is_safe(url):
            continue
        seen.add(url)
        result.append({key: peer[key] for key in ("node_id", "name", "role", "public_url", "public_key", "last_seen") if key in peer})
    for url in cfg("bootstrap_servers", []):
        normalized = normalize_server_url(str(url))
        if normalized and normalized not in seen:
            seen.add(normalized)
            result.append({"node_id": "", "name": "Discovered server", "role": "server", "public_url": normalized, "public_key": "", "last_seen": 0})
    return result


def peer_list(active_only: bool = True) -> list[dict[str, Any]]:
    cutoff = now() - int(cfg("peer_ttl_seconds", 180))
    query = "SELECT * FROM peers" + (" WHERE last_seen>=?" if active_only else "") + " ORDER BY role DESC,node_id"
    with db() as conn:
        rows = conn.execute(query, (cutoff,) if active_only else ()).fetchall()
    return [dict(row) for row in rows]


def csrf(request: Request) -> str:
    token = request.session.get("csrf")
    if not token:
        token = secrets.token_urlsafe(24)
        request.session["csrf"] = token
    return token


def require_csrf(request: Request, token: str) -> None:
    if not hmac.compare_digest(request.session.get("csrf", ""), token):
        raise HTTPException(403, "Invalid CSRF token")


def is_authenticated(request: Request) -> bool:
    return request.session.get("authenticated") is True


def require_login(request: Request) -> None:
    if not is_authenticated(request):
        raise HTTPException(401, "Login required")


def page(title: str, body: str, request: Request, refresh: int | None = None) -> HTMLResponse:
    meta = f'<meta http-equiv="refresh" content="{refresh}">' if refresh else ""
    nav = ""
    if is_authenticated(request):
        nav = '<nav><a href="/">Dashboard</a><a href="/settings">Settings</a><a href="/password">Password</a><a href="/logout">Logout</a></nav>'
    return HTMLResponse(f"""<!doctype html><html><head><meta charset="utf-8">{meta}
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <title>{html.escape(title)} · {APP_NAME}</title>
    <style>
    :root{{--bg:#f4f6f9;--card:#fff;--ink:#17202a;--muted:#667085;--line:#d9dee7;--accent:#155eef}}
    *{{box-sizing:border-box}} body{{font:15px system-ui,-apple-system,Segoe UI,sans-serif;margin:auto;max-width:1240px;padding:20px;background:var(--bg);color:var(--ink)}}
    header{{display:flex;justify-content:space-between;align-items:center;gap:18px;flex-wrap:wrap}} header h1{{font-size:25px;margin:5px 0}}
    nav a{{margin-left:14px;text-decoration:none;color:var(--accent);font-weight:600}}
    .card{{background:var(--card);padding:20px;margin:15px 0;border-radius:12px;box-shadow:0 1px 5px #0002}}
    .grid{{display:grid;grid-template-columns:repeat(auto-fit,minmax(290px,1fr));gap:15px}} .grid .card{{margin:0}}
    table{{width:100%;border-collapse:collapse;display:block;overflow-x:auto}} th,td{{padding:9px;border-bottom:1px solid var(--line);text-align:left;vertical-align:top;white-space:nowrap}}
    input,select,textarea,button{{font:inherit;padding:10px;margin:5px 0;max-width:100%;border:1px solid #b8c1cf;border-radius:7px}}
    input[type=text],input[type=password],input[type=number],textarea,select{{width:100%}} textarea{{min-height:110px;font-family:ui-monospace,monospace}}
    button{{background:var(--accent);border-color:var(--accent);color:white;cursor:pointer;font-weight:650}} button.secondary{{background:white;color:var(--ink);border-color:#98a2b3}}
    label{{display:block;margin:9px 0;font-weight:600}} label.inline{{display:flex;align-items:center;gap:8px;font-weight:500}} label.inline input{{width:auto}}
    .muted{{color:var(--muted)}} .ok{{color:#067647}} .warn{{color:#b54708}} .danger{{color:#b42318}} code{{word-break:break-all}} .pill{{display:inline-block;padding:3px 8px;border-radius:999px;background:#eef4ff}}
    footer{{margin:24px 0 4px;color:var(--muted);font-size:12px;text-align:center}}
    </style></head><body><header><h1>{APP_NAME}</h1>{nav}</header>{body}<footer>{APP_NAME} {APP_VERSION}</footer></body></html>""")


@app.get("/health")
async def health() -> dict[str, Any]:
    return {"ok": True, "version": APP_VERSION, "node_id": NODE_ID, "role": cfg("role", "client")}


@app.get("/setup", response_class=HTMLResponse)
async def setup_get(request: Request, token: str = "") -> HTMLResponse:
    if PASSWORD_HASH_PATH.exists():
        return RedirectResponse("/login", 303)
    expected = SETUP_TOKEN_PATH.read_text(encoding="utf-8").strip() if SETUP_TOKEN_PATH.exists() else ""
    if not expected or not hmac.compare_digest(expected, token):
        raise HTTPException(403, "Use the one-time setup URL printed by the installer")
    body = f"""<div class="card"><h2>First-use setup</h2>
    <p>Your unique node identifier is <code>{NODE_ID}</code>. It is generated automatically and cannot collide under normal UUID guarantees.</p>
    <form method="post"><input type="hidden" name="token" value="{html.escape(token)}">
    <label>New login password<input type="password" name="password" minlength="12" required autocomplete="new-password"></label>
    <label>Confirm password<input type="password" name="confirm" minlength="12" required autocomplete="new-password"></label>
    <button>Create password and continue</button></form></div>"""
    return page("Setup", body, request)


@app.post("/setup")
async def setup_post(request: Request, token: str = Form(...), password: str = Form(...), confirm: str = Form(...)):
    if PASSWORD_HASH_PATH.exists():
        return RedirectResponse("/login", 303)
    expected = SETUP_TOKEN_PATH.read_text(encoding="utf-8").strip() if SETUP_TOKEN_PATH.exists() else ""
    if not expected or not hmac.compare_digest(expected, token):
        raise HTTPException(403, "Invalid setup token")
    if password != confirm or len(password) < 12:
        raise HTTPException(400, "Passwords must match and contain at least 12 characters")
    atomic_write(PASSWORD_HASH_PATH, PH.hash(password) + "\n")
    with contextlib.suppress(FileNotFoundError):
        SETUP_TOKEN_PATH.unlink()
    request.session["authenticated"] = True
    request.session["csrf"] = secrets.token_urlsafe(24)
    return RedirectResponse("/settings?first=1", 303)


@app.get("/login", response_class=HTMLResponse)
async def login_get(request: Request, error: str = "") -> HTMLResponse:
    if not PASSWORD_HASH_PATH.exists():
        return page("Setup required", "<div class=card>Use the one-time setup link printed by the installer.</div>", request)
    error_html = '<p class="warn">Invalid credentials.</p>' if error else ""
    body = f'<div class="card"><h2>Login</h2>{error_html}<form method="post"><label>Password<input type="password" name="password" required autofocus></label><button>Login</button></form></div>'
    return page("Login", body, request)


@app.post("/login")
async def login_post(request: Request, password: str = Form(...)):
    client = request.client.host if request.client else "unknown"
    cutoff = now() - 300
    attempts = [value for value in LOGIN_ATTEMPTS.get(client, []) if value >= cutoff]
    LOGIN_ATTEMPTS[client] = attempts
    if len(attempts) >= 5:
        raise HTTPException(429, "Too many login attempts; retry later")
    try:
        PH.verify(PASSWORD_HASH_PATH.read_text(encoding="utf-8").strip(), password)
    except (VerifyMismatchError, FileNotFoundError):
        LOGIN_ATTEMPTS[client].append(now())
        await asyncio.sleep(0.8)
        return RedirectResponse("/login?error=1", 303)
    LOGIN_ATTEMPTS.pop(client, None)
    request.session.clear()
    request.session["authenticated"] = True
    csrf(request)
    return RedirectResponse("/", 303)


@app.get("/logout")
async def logout(request: Request):
    request.session.clear()
    return RedirectResponse("/login", 303)


@app.get("/password", response_class=HTMLResponse)
async def password_get(request: Request) -> HTMLResponse:
    require_login(request)
    body = f"""<div class="card"><h2>Change password</h2><form method="post">
    <input type="hidden" name="csrf_token" value="{csrf(request)}">
    <label>Current password<input type="password" name="current" required></label>
    <label>New password<input type="password" name="new" minlength="12" required></label>
    <label>Confirm new password<input type="password" name="confirm" minlength="12" required></label>
    <button>Change password</button></form></div>"""
    return page("Password", body, request)


@app.post("/password")
async def password_post(request: Request, csrf_token: str = Form(...), current: str = Form(...), new: str = Form(...), confirm: str = Form(...)):
    require_login(request)
    require_csrf(request, csrf_token)
    try:
        PH.verify(PASSWORD_HASH_PATH.read_text(encoding="utf-8").strip(), current)
    except Exception as exc:
        raise HTTPException(403, "Current password is incorrect") from exc
    if new != confirm or len(new) < 12:
        raise HTTPException(400, "New passwords must match and be at least 12 characters")
    atomic_write(PASSWORD_HASH_PATH, PH.hash(new) + "\n")
    return RedirectResponse("/?notice=password", 303)


def split_urls(raw: str) -> list[str]:
    values = [part.strip().rstrip("/") for part in re.split(r"[\n,]+", raw) if part.strip()]
    return list(dict.fromkeys(values))


def validate_configured_url(url: str, allow_private: bool) -> str:
    url = url.strip().rstrip("/")
    if not url:
        return ""
    if not url_is_syntactically_valid(url):
        raise HTTPException(400, f"Invalid URL: {url}")
    parsed = urlparse(url)
    if not allow_private and host_is_non_public(parsed.hostname or ""):
        raise HTTPException(400, "Enable private/LAN peer URLs before saving a private or loopback address")
    return url


def refresh_owned_announcements() -> list[tuple[dict[str, Any], Path]]:
    refreshed: list[tuple[dict[str, Any], Path]] = []
    public_url = str(cfg("public_url", "")).rstrip("/") if cfg("role") == "server" else ""
    with db() as conn:
        rows = conn.execute(
            "SELECT * FROM local_files WHERE kind='shared' AND owner_id=?",
            (NODE_ID,),
        ).fetchall()
    for row in rows:
        path = Path(row["path"])
        if not path.is_file():
            continue
        stored_name = path.name
        prefix = f"{row['file_id']}_"
        filename = stored_name[len(prefix):] if stored_name.startswith(prefix) else stored_name
        sources: list[dict[str, str]] = []
        if public_url:
            sources.append({
                "node_id": NODE_ID,
                "url": public_url,
                "kind": "cache" if cfg("role") == "server" else "direct",
            })
        announcement = make_announcement(
            row["file_id"], NODE_ID, filename, row["category"], int(row["size"]), row["sha256"], sources
        )
        upsert_file(announcement)
        refreshed.append((announcement, path))
    return refreshed


async def reconnect_and_reannounce(sync_first: bool = False) -> None:
    if sync_first:
        for url in list(cfg("bootstrap_servers", []))[:100]:
            try:
                await sync_target(str(url).rstrip("/"))
            except Exception as exc:
                LOG.debug("Initial sync with %s failed: %s", url, exc)
    for announcement, path in refresh_owned_announcements():
        await broadcast_announcement(announcement)
        if int(cfg("replication_factor", 2)) > 0:
            await replicate_local_file(announcement["file_id"], path, announcement)


@app.get("/settings", response_class=HTMLResponse)
async def settings_get(request: Request, saved: str = "", joined: str = "", first: str = "", error: str = "") -> HTMLResponse:
    require_login(request)
    role = str(cfg("role", "client"))
    public_url = str(cfg("public_url", "")) if role == "server" else ""
    checked_private = "checked" if cfg("allow_private_peer_urls", False) else ""
    checked_accept = "checked" if cfg("auto_accept", True) else ""
    checked_join = "checked" if cfg("allow_url_join", True) else ""
    notice = ""
    if saved:
        notice = '<p class="ok">Settings saved. Mesh synchronization will use them immediately.</p>'
    elif joined:
        notice = '<p class="ok">Connected successfully. The full public-server list and network catalog are being synchronized.</p>'
    elif first:
        notice = '<p class="ok">Password created. Add one public server URL below to join its mesh.</p>'
    elif error:
        notice = f'<p class="danger">{html.escape(error)}</p>'

    server_rows = []
    for server in known_public_servers():
        url = str(server.get("public_url") or "")
        if not url:
            continue
        node = str(server.get("node_id") or "unknown")
        seen = int(server.get("last_seen") or 0)
        status = f"{max(0, now() - seen)}s ago" if seen else "not contacted yet"
        server_rows.append(
            f"<tr><td>{html.escape(url)}</td><td><code>{html.escape(node)}</code></td><td>{html.escape(status)}</td>"
            f"<td><form method=\"post\" action=\"/servers/remove\"><input type=\"hidden\" name=\"csrf_token\" value=\"{csrf(request)}\"><input type=\"hidden\" name=\"server_url\" value=\"{html.escape(url)}\"><button class=\"secondary\">Remove</button></form></td></tr>"
        )
    servers_html = "".join(server_rows) or '<tr><td colspan="4">No public servers are known. Add one HTTPS URL below.</td></tr>'
    server_hidden = "" if role == "server" else "display:none"
    body = f"""{notice}
    <div class="grid">
      <div class="card"><h2>Node identity</h2>
        <p>Node ID<br><code>{NODE_ID}</code></p>
        <p>Network fingerprint<br><code>{network_id()}</code></p>
        <p class="muted">The node ID is generated automatically. A new installation starts with its own mesh and adopts another mesh automatically when it joins through a public server URL.</p>
      </div>
      <div class="card"><h2>How joining works</h2>
        <p>A client needs only one public server's HTTPS URL. That server enrolls the node and supplies its current public-server list. Later synchronization merges newly discovered servers without duplicates.</p>
        <p class="warn">URL-only enrollment means anyone who knows an enrollment-enabled public server URL may request membership. Disable new joins on a closed network.</p>
      </div>
    </div>
    <div class="card"><h2>Join or add a public server</h2>
      <form method="post" action="/servers/join">
        <input type="hidden" name="csrf_token" value="{csrf(request)}">
        <label>Public server HTTPS URL<input type="text" name="server_url" placeholder="https://mesh.example.com" required></label>
        <button>Connect and synchronize</button>
      </form>
      <p class="muted">Public HTTPS is required. Private HTTP/LAN addresses work only when private peer URLs are enabled below.</p>
    </div>
    <div class="card"><h2>Known public servers</h2>
      <table><tr><th>URL</th><th>Node ID</th><th>Last contact</th><th>Action</th></tr>{servers_html}</table>
      <p class="muted">This list is updated automatically from every connected public server and deduplicated by normalized URL and node identity.</p>
    </div>
    <div class="card"><h2>Application settings</h2>
      <form method="post" action="/settings">
        <input type="hidden" name="csrf_token" value="{csrf(request)}">
        <label>Node role
          <select name="role" id="node-role" onchange="document.getElementById('server-only').style.display=this.value==='server'?'block':'none'">
            <option value="client" {'selected' if role == 'client' else ''}>Client / private node</option>
            <option value="server" {'selected' if role == 'server' else ''}>Public server / relay and cache</option>
          </select>
        </label>
        <div id="server-only" style="{server_hidden}">
          <label>Public server URL<input type="text" name="public_url" value="{html.escape(public_url)}" placeholder="https://mesh.example.com"></label>
          <p class="muted">Only public servers need this URL. Clients never advertise or require a public URL.</p>
          <label class="inline"><input type="checkbox" name="allow_url_join" value="true" {checked_join}> Allow new nodes to join this mesh using this server's URL</label>
          <label class="inline"><input type="checkbox" name="auto_accept" value="true" {checked_accept}> Accept authenticated cache uploads from mesh members</label>
          <div class="grid">
            <label>Replication factor<input type="number" name="replication_factor" min="0" max="20" value="{int(cfg('replication_factor', 2))}"></label>
            <label>Server cache limit (GB)<input type="number" name="max_cache_gb" min="1" max="1048576" value="{int(cfg('max_cache_gb', 100))}"></label>
          </div>
        </div>
        <label>Maximum uploaded/shared file size (MB)<input type="number" name="max_upload_mb" min="1" max="1048576" value="{int(cfg('max_upload_mb', 2048))}"></label>
        <label class="inline"><input type="checkbox" name="allow_private" value="true" {checked_private}> Allow private, loopback, LAN, and HTTP server URLs</label>
        <button>Save settings</button>
      </form>
    </div>"""
    return page("Settings", body, request)


@app.post("/settings")
async def settings_post(
    request: Request,
    csrf_token: str = Form(...),
    role: str = Form(...),
    public_url: str = Form(""),
    allow_private: str = Form("false"),
    allow_url_join: str = Form("false"),
    auto_accept: str = Form("false"),
    replication_factor: int = Form(2),
    max_upload_mb: int = Form(2048),
    max_cache_gb: int = Form(100),
):
    require_login(request)
    require_csrf(request, csrf_token)
    if role not in {"client", "server"}:
        raise HTTPException(400, "Invalid node role")
    allow = allow_private == "true"
    public = validate_configured_url(public_url, allow) if role == "server" else ""
    if role == "server" and public and not allow and urlparse(public).scheme != "https":
        raise HTTPException(400, "Public servers must use an HTTPS public URL unless private/LAN URLs are explicitly enabled")
    if not 0 <= replication_factor <= 20:
        raise HTTPException(400, "Replication factor must be between 0 and 20")
    if not 1 <= max_upload_mb <= 1048576 or not 1 <= max_cache_gb <= 1048576:
        raise HTTPException(400, "Upload and cache limits are outside the allowed range")
    async with SETTINGS_LOCK:
        save_settings({
            "role": role,
            "public_url": public,
            "allow_private_peer_urls": allow,
            "allow_url_join": role == "server" and allow_url_join == "true",
            "auto_accept": role == "server" and auto_accept == "true",
            "replication_factor": replication_factor,
            "max_upload_mb": max_upload_mb,
            "max_cache_gb": max_cache_gb,
        })
        merge_server_urls([])
    asyncio.create_task(reconnect_and_reannounce(sync_first=True))
    return RedirectResponse("/settings?saved=1", 303)


def request_uses_https(request: Request) -> bool:
    # Uvicorn rewrites request.url.scheme only for proxy addresses explicitly
    # trusted by --forwarded-allow-ips. Do not trust a raw X-Forwarded-Proto
    # header from an arbitrary Internet client.
    return request.url.scheme == "https"


async def enroll_through_server(server_url: str) -> None:
    allow = bool(cfg("allow_private_peer_urls", False))
    url = validate_configured_url(server_url, allow)
    parsed = urlparse(url)
    if not allow and parsed.scheme != "https":
        raise HTTPException(400, "Joining a public server requires an HTTPS URL")
    await assert_resolved_peer_allowed(url)
    payload = json.dumps({"node": local_info()}, separators=(",", ":"), sort_keys=True).encode()
    try:
        async with httpx.AsyncClient(timeout=30, follow_redirects=False) as client:
            response = await client.post(url + "/api/mesh/join", content=payload, headers={"Content-Type": "application/json"})
            response.raise_for_status()
            result = response.json()
    except httpx.HTTPStatusError as exc:
        detail = exc.response.text[:300]
        raise HTTPException(502, f"The public server refused enrollment: {detail}") from exc
    except Exception as exc:
        raise HTTPException(502, f"Could not reach the public server: {exc}") from exc
    secret = result.get("mesh_secret")
    if not isinstance(secret, str) or len(secret.strip()) < 32:
        raise HTTPException(502, "The public server returned invalid mesh enrollment data")
    atomic_write(MESH_SECRET_PATH, secret.strip() + "\n")
    reset_remote_state()
    server_infos = [result.get("node", {}), *result.get("servers", [])]
    urls = [url]
    for info in server_infos:
        if isinstance(info, dict):
            info = {**info, "last_seen": now()}
            upsert_peer(info, url)
            if info.get("role") == "server" and info.get("public_url"):
                urls.append(str(info["public_url"]))
    merge_server_urls(urls)
    for item in result.get("catalog", [])[:10000]:
        try:
            item = dict(item)
            item["event_id"] = str(uuid.uuid4())
            upsert_file(item)
        except Exception as exc:
            LOG.debug("Ignored bad enrollment catalog item: %s", exc)
    await sync_target(url)


@app.post("/servers/join")
async def servers_join(request: Request, csrf_token: str = Form(...), server_url: str = Form(...)):
    require_login(request)
    require_csrf(request, csrf_token)
    await enroll_through_server(server_url.strip().rstrip("/"))
    return RedirectResponse("/settings?joined=1", 303)


@app.post("/servers/remove")
async def servers_remove(request: Request, csrf_token: str = Form(...), server_url: str = Form(...)):
    require_login(request)
    require_csrf(request, csrf_token)
    remove = normalize_server_url(server_url)
    async with SETTINGS_LOCK:
        remaining = [normalize_server_url(str(value)) for value in cfg("bootstrap_servers", []) if normalize_server_url(str(value)) != remove]
        save_settings({"bootstrap_servers": list(dict.fromkeys(remaining))})
    with db() as conn:
        conn.execute("DELETE FROM peers WHERE public_url=?", (remove,))
    return RedirectResponse("/settings?saved=1", 303)


def reset_remote_state() -> None:
    with db() as conn:
        remote_ids = [row["file_id"] for row in conn.execute("SELECT file_id FROM files WHERE owner_id != ?", (NODE_ID,)).fetchall()]
        conn.execute("DELETE FROM peers")
        conn.execute("DELETE FROM seen_events")
        conn.execute("DELETE FROM seen_nonces")
        conn.execute("DELETE FROM files WHERE owner_id != ?", (NODE_ID,))
        if remote_ids:
            conn.executemany("DELETE FROM file_actions WHERE file_id=?", ((file_id,) for file_id in remote_ids))


@app.get("/", response_class=HTMLResponse)
async def dashboard(request: Request, notice: str = "") -> HTMLResponse:
    if not PASSWORD_HASH_PATH.exists():
        return RedirectResponse("/login", 303)
    if not is_authenticated(request):
        return RedirectResponse("/login", 303)
    peers, files, token = peer_list(), catalog(), csrf(request)
    own_categories = sorted({item["category"] for item in files if item["owner_id"] == NODE_ID})
    category_options = "".join(f'<option value="{html.escape(category)}">' for category in own_categories)
    peer_rows = "".join(
        f"<tr><td><code>{html.escape(peer['node_id'])}</code></td><td>{html.escape(peer['role'])}</td><td>{html.escape(peer.get('public_url') or 'outbound client')}</td><td>{max(0, now()-int(peer['last_seen']))}s ago</td></tr>"
        for peer in peers
    ) or '<tr><td colspan="4">No active peers yet</td></tr>'

    pending_rows: list[str] = []
    accepted_rows: list[str] = []
    declined_rows: list[str] = []
    shared_rows: list[str] = []
    for item in files:
        action_state = file_action(item["file_id"])
        state = action_state["state"]
        if item["owner_id"] == NODE_ID:
            shared_rows.append(
                f"<tr><td>{html.escape(item['category'])}</td><td>{html.escape(item['filename'])}</td><td>{int(item['size']):,}</td><td>{len(item['sources'])}</td></tr>"
            )
            continue
        options = "".join(
            f'<option value="{html.escape(source["url"])}">{html.escape(source["node_id"][:12])} · {html.escape(source["kind"])}</option>'
            for source in item["sources"] if source.get("url")
        )
        if state == "accepted":
            path = Path(action_state.get("downloaded_path") or "")
            if path.is_file():
                accepted_rows.append(
                    f"<tr><td><code>{html.escape(item['owner_id'])}</code></td><td>{html.escape(item['category'])}</td><td>{html.escape(item['filename'])}</td><td>{int(item['size']):,}</td>"
                    f"<td><a href=\"/files/{item['file_id']}/browser\"><button>Download through browser</button></a></td></tr>"
                )
            else:
                set_file_action(item["file_id"], "pending", "", "Local copy is missing; accept it again")
                state = "pending"
        if state == "downloading":
            accepted_rows.append(
                f"<tr><td><code>{html.escape(item['owner_id'])}</code></td><td>{html.escape(item['category'])}</td><td>{html.escape(item['filename'])}</td><td>{int(item['size']):,}</td><td><span class=\"pill\">Downloading locally…</span></td></tr>"
            )
        elif state == "declined":
            declined_rows.append(
                f"<tr><td><code>{html.escape(item['owner_id'])}</code></td><td>{html.escape(item['category'])}</td><td>{html.escape(item['filename'])}</td>"
                f"<td><form method=\"post\" action=\"/files/{item['file_id']}/restore\"><input type=\"hidden\" name=\"csrf_token\" value=\"{token}\"><button class=\"secondary\">Show again</button></form></td></tr>"
            )
        elif state == "pending":
            error_text = html.escape(action_state.get("error_text") or "")
            error_html = f'<div class="danger">{error_text}</div>' if error_text else ""
            pending_rows.append(
                f"<tr><td><code>{html.escape(item['owner_id'])}</code></td><td>{html.escape(item['category'])}</td><td>{html.escape(item['filename'])}</td><td>{int(item['size']):,}</td><td>{len(item['sources'])}</td>"
                f"<td>{error_html}<form method=\"post\" action=\"/files/{item['file_id']}/accept\"><input type=\"hidden\" name=\"csrf_token\" value=\"{token}\"><select name=\"source_url\">{options}</select><button {'disabled' if not options else ''}>Accept</button></form>"
                f"<form method=\"post\" action=\"/files/{item['file_id']}/decline\"><input type=\"hidden\" name=\"csrf_token\" value=\"{token}\"><button class=\"secondary\">Decline</button></form></td></tr>"
            )

    pending_html = "".join(pending_rows) or '<tr><td colspan="6">No pending file announcements</td></tr>'
    accepted_html = "".join(accepted_rows) or '<tr><td colspan="5">No accepted local downloads</td></tr>'
    declined_html = "".join(declined_rows) or '<tr><td colspan="4">No declined announcements</td></tr>'
    shared_html = "".join(shared_rows) or '<tr><td colspan="4">You have not shared any files</td></tr>'
    notice_html = '<p class="ok">Password changed.</p>' if notice == "password" else ""
    public_status = str(cfg("public_url", "")) if cfg("role") == "server" else "Not required for clients"
    body = f"""{notice_html}
    <div class="grid">
      <div class="card"><h2>Node status</h2><p>Unique ID<br><code>{NODE_ID}</code></p><p>Role: <span class="pill">{html.escape(str(cfg('role', 'client')))}</span></p><p>Public URL: {html.escape(public_status or 'not configured')}</p></div>
      <div class="card"><h2>Storage</h2><p>Shared: <code>{SHARED_DIR}</code><br>Accepted downloads: <code>{DOWNLOAD_DIR}</code><br>Server cache: <code>{CACHE_DIR}</code></p></div>
    </div>
    <div class="card"><h2>Share a file</h2><form method="post" action="/share" enctype="multipart/form-data">
      <input type="hidden" name="csrf_token" value="{token}">
      <label>File<input type="file" name="upload" required></label>
      <label>Category<input type="text" name="category" list="known-categories" value="Uncategorized" required><datalist id="known-categories">{category_options}</datalist></label>
      <label class="inline"><input type="checkbox" name="replicate" value="true" checked> Place a copy on available public servers so private clients can share it</label>
      <button>Upload and announce</button></form>
      <p class="muted">Clients do not need a public URL. They announce outward through the public-server list learned from the mesh.</p>
    </div>
    <div class="card"><h2>Pending file announcements</h2><p>Accept downloads the file into the local categorized Downloads directory. The browser download button appears only after the local copy passes integrity verification.</p><table><tr><th>Owner</th><th>Category</th><th>File</th><th>Bytes</th><th>Sources</th><th>Decision</th></tr>{pending_html}</table></div>
    <div class="card"><h2>Accepted local files</h2><table><tr><th>Owner</th><th>Category</th><th>File</th><th>Bytes</th><th>Action</th></tr>{accepted_html}</table></div>
    <div class="card"><h2>Files you share</h2><table><tr><th>Category</th><th>File</th><th>Bytes</th><th>Public sources</th></tr>{shared_html}</table></div>
    <div class="card"><h2>Visible participants</h2><table><tr><th>Node ID</th><th>Role</th><th>Reachability</th><th>Last seen</th></tr>{peer_rows}</table></div>
    <div class="card"><h2>Declined announcements</h2><table><tr><th>Owner</th><th>Category</th><th>File</th><th>Action</th></tr>{declined_html}</table></div>"""
    return page("Dashboard", body, request, refresh=20)


async def stream_upload(upload: UploadFile, destination: Path, limit: int) -> tuple[int, str]:
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary = TMP_DIR / (secrets.token_hex(12) + ".part")
    total, digest = 0, hashlib.sha256()
    try:
        with temporary.open("wb") as output:
            while chunk := await upload.read(1024 * 1024):
                total += len(chunk)
                if total > limit:
                    raise HTTPException(413, "File exceeds configured limit")
                digest.update(chunk)
                output.write(chunk)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, destination)
        return total, digest.hexdigest()
    finally:
        with contextlib.suppress(FileNotFoundError):
            temporary.unlink()


def make_announcement(file_id: str, owner_id: str, filename: str, category: str, size: int, sha256: str, sources: list[dict[str, str]]) -> dict[str, Any]:
    return {
        "file_id": file_id,
        "owner_id": owner_id,
        "owner_name": node_label(owner_id),
        "filename": filename,
        "category": category,
        "size": size,
        "sha256": sha256,
        "sources": sources,
        "updated_at": now(),
        "event_id": str(uuid.uuid4()),
        "hops": 0,
    }


@app.post("/share")
async def share(request: Request, csrf_token: str = Form(...), category: str = Form(...), replicate: str = Form("false"), upload: UploadFile = File(...)):
    require_login(request)
    require_csrf(request, csrf_token)
    filename = sanitize_segment(upload.filename or "file", "file")
    category = sanitize_segment(category)
    file_id = uuid.uuid4().hex
    path = SHARED_DIR / category / f"{file_id}_{filename}"
    limit = int(cfg("max_upload_mb", 2048)) * 1024 * 1024
    size, sha256 = await stream_upload(upload, path, limit)
    sources: list[dict[str, str]] = []
    public_url = str(cfg("public_url", "")).rstrip("/") if cfg("role") == "server" else ""
    if public_url:
        sources.append({"node_id": NODE_ID, "url": public_url, "kind": "server"})
    announcement = make_announcement(file_id, NODE_ID, filename, category, size, sha256, sources)
    with db() as conn:
        conn.execute(
            "INSERT OR REPLACE INTO local_files VALUES(?,?,?,?,?,?,?,?)",
            (file_id, str(path), "shared", NODE_ID, category, size, sha256, now()),
        )
    upsert_file(announcement)
    await broadcast_announcement(announcement)
    if replicate == "true":
        asyncio.create_task(replicate_local_file(file_id, path, announcement))
    return RedirectResponse("/", 303)


async def mesh_json(method: str, base_url: str, path: str, payload: dict[str, Any], timeout: float = 20.0) -> dict[str, Any]:
    await assert_resolved_peer_allowed(base_url)
    body = json.dumps(payload, separators=(",", ":"), sort_keys=True).encode()
    headers = signed_headers(method, path, hashlib.sha256(body).hexdigest())
    headers["Content-Type"] = "application/json"
    async with httpx.AsyncClient(timeout=timeout, follow_redirects=False) as client:
        response = await client.request(method, base_url.rstrip("/") + path, content=body, headers=headers)
        response.raise_for_status()
        return response.json()


async def broadcast_announcement(announcement: dict[str, Any], exclude: str = "") -> None:
    if int(announcement.get("hops", 0)) >= 8:
        return
    payload = dict(announcement)
    payload["hops"] = int(payload.get("hops", 0)) + 1
    targets = [
        peer for peer in peer_list()
        if peer["role"] == "server" and peer.get("public_url") and peer["node_id"] != exclude
    ]

    async def send(peer: dict[str, Any]) -> None:
        try:
            await mesh_json("POST", peer["public_url"], "/api/mesh/announce", payload)
        except Exception as exc:
            LOG.debug("Announcement to %s failed: %s", peer["public_url"], exc)

    await asyncio.gather(*(send(peer) for peer in targets), return_exceptions=True)


async def replicate_local_file(file_id: str, path: Path, announcement: dict[str, Any]) -> None:
    factor = max(0, int(cfg("replication_factor", 2)))
    current = file_record(file_id) or announcement
    existing_nodes = {source.get("node_id") for source in current.get("sources", []) if source.get("kind") == "cache"}
    needed = max(0, factor - len(existing_nodes - {NODE_ID}))
    servers = [
        peer for peer in peer_list()
        if peer["role"] == "server"
        and peer.get("public_url")
        and peer["node_id"] != NODE_ID
        and peer["node_id"] not in existing_nodes
    ][:needed]
    for peer in servers:
        try:
            endpoint = f"/api/mesh/cache/{file_id}"
            headers = signed_headers("PUT", endpoint, announcement["sha256"])
            headers["X-Mesh-Metadata"] = base64.urlsafe_b64encode(
                json.dumps(announcement, separators=(",", ":")).encode()
            ).decode().rstrip("=")

            async def content() -> AsyncIterator[bytes]:
                with path.open("rb") as handle:
                    while chunk := handle.read(1024 * 1024):
                        yield chunk

            await assert_resolved_peer_allowed(peer["public_url"])
            async with httpx.AsyncClient(timeout=httpx.Timeout(30, read=3600), follow_redirects=False) as client:
                response = await client.put(peer["public_url"].rstrip("/") + endpoint, headers=headers, content=content())
                response.raise_for_status()
                updated = response.json().get("announcement")
                if updated:
                    upsert_file(updated)
        except Exception as exc:
            LOG.warning("Replication to %s failed: %s", peer.get("public_url"), exc)


def download_destination(record: dict[str, Any]) -> Path:
    category = sanitize_segment(record["category"])
    owner_dir = sanitize_segment(record["owner_id"], "owner")
    filename = sanitize_segment(record["filename"], "file")
    destination = DOWNLOAD_DIR / category / owner_dir / filename
    if destination.exists():
        destination = destination.with_name(f"{record['file_id'][:8]}_{filename}")
    return destination


async def fetch_to_download(record: dict[str, Any], preferred_source: str) -> Path:
    candidates = [preferred_source.rstrip("/")] + [str(source["url"]).rstrip("/") for source in record["sources"] if source.get("url")]
    candidates = list(dict.fromkeys(value for value in candidates if value))
    destination = download_destination(record)
    destination.parent.mkdir(parents=True, exist_ok=True)
    with db() as conn:
        local = conn.execute("SELECT path FROM local_files WHERE file_id=?", (record["file_id"],)).fetchone()
    if local and Path(local["path"]).is_file():
        shutil.copy2(local["path"], destination)
        return destination
    last_error = "No available source"
    for source_url in candidates:
        endpoint = f"/api/files/{record['file_id']}"
        temporary = TMP_DIR / (secrets.token_hex(12) + ".part")
        digest, total = hashlib.sha256(), 0
        try:
            await assert_resolved_peer_allowed(source_url)
            headers = signed_headers("GET", endpoint, hashlib.sha256(b"").hexdigest())
            async with httpx.AsyncClient(timeout=httpx.Timeout(30, read=3600), follow_redirects=False) as client:
                async with client.stream("GET", source_url + endpoint, headers=headers) as response:
                    response.raise_for_status()
                    with temporary.open("wb") as output:
                        async for chunk in response.aiter_bytes(1024 * 1024):
                            total += len(chunk)
                            digest.update(chunk)
                            output.write(chunk)
                        output.flush()
                        os.fsync(output.fileno())
            if total != int(record["size"]) or digest.hexdigest() != record["sha256"]:
                raise ValueError("Downloaded file failed integrity validation")
            os.replace(temporary, destination)
            return destination
        except Exception as exc:
            last_error = str(exc)
            LOG.warning("Download of %s from %s failed: %s", record["file_id"], source_url, exc)
        finally:
            with contextlib.suppress(FileNotFoundError):
                temporary.unlink()
    raise RuntimeError(last_error)


async def accepted_download_worker(file_id: str, preferred_source: str) -> None:
    try:
        record = file_record(file_id)
        if not record:
            raise RuntimeError("The announcement no longer exists")
        destination = await fetch_to_download(record, preferred_source)
        with db() as conn:
            conn.execute(
                "INSERT OR REPLACE INTO local_files VALUES(?,?,?,?,?,?,?,?)",
                (file_id, str(destination), "download", record["owner_id"], record["category"], int(record["size"]), record["sha256"], now()),
            )
        set_file_action(file_id, "accepted", str(destination), "")
        public_url = str(cfg("public_url", "")).rstrip("/") if cfg("role") == "server" else ""
        if public_url:
            updated = dict(record)
            updated["sources"] = normalize_sources(list(record.get("sources", [])) + [{"node_id": NODE_ID, "url": public_url, "kind": "accepted"}])
            updated["event_id"] = str(uuid.uuid4())
            updated["updated_at"] = now()
            updated["hops"] = 0
            upsert_file(updated)
            await broadcast_announcement(updated)
    except asyncio.CancelledError:
        set_file_action(file_id, "declined", "", "")
        raise
    except Exception as exc:
        set_file_action(file_id, "pending", "", str(exc))
        LOG.exception("Accepted download failed for %s", file_id)
    finally:
        DOWNLOAD_TASKS.pop(file_id, None)


@app.post("/files/{file_id}/accept")
async def accept_file(request: Request, file_id: str, csrf_token: str = Form(...), source_url: str = Form(...)):
    require_login(request)
    require_csrf(request, csrf_token)
    record = file_record(file_id)
    if not record or record["owner_id"] == NODE_ID:
        raise HTTPException(404, "Unknown remote file")
    allowed = {str(source["url"]).rstrip("/") for source in record["sources"] if source.get("url")}
    preferred = source_url.rstrip("/")
    if preferred not in allowed:
        raise HTTPException(400, "Unknown source")
    task = DOWNLOAD_TASKS.get(file_id)
    if not task or task.done():
        set_file_action(file_id, "downloading", "", "")
        DOWNLOAD_TASKS[file_id] = asyncio.create_task(accepted_download_worker(file_id, preferred))
    return RedirectResponse("/", 303)


@app.post("/files/{file_id}/decline")
async def decline_file(request: Request, file_id: str, csrf_token: str = Form(...)):
    require_login(request)
    require_csrf(request, csrf_token)
    task = DOWNLOAD_TASKS.get(file_id)
    if task and not task.done():
        task.cancel()
    set_file_action(file_id, "declined", "", "")
    return RedirectResponse("/", 303)


@app.post("/files/{file_id}/restore")
async def restore_file(request: Request, file_id: str, csrf_token: str = Form(...)):
    require_login(request)
    require_csrf(request, csrf_token)
    if not file_record(file_id):
        raise HTTPException(404, "Unknown file")
    set_file_action(file_id, "pending", "", "")
    return RedirectResponse("/", 303)


@app.get("/files/{file_id}/browser")
async def browser_download(request: Request, file_id: str):
    require_login(request)
    record = file_record(file_id)
    action = file_action(file_id)
    path = Path(action.get("downloaded_path") or "")
    if not record or action.get("state") != "accepted" or not path.is_file():
        raise HTTPException(404, "Accept and finish downloading this file locally first")
    return FileResponse(path, filename=sanitize_segment(record["filename"], "file"), media_type="application/octet-stream")


@app.post("/api/mesh/join")
async def api_join(request: Request):
    if cfg("role") != "server" or not cfg("allow_url_join", True):
        raise HTTPException(403, "This public server is not accepting new URL-based joins")
    if not request_uses_https(request) and not cfg("allow_private_peer_urls", False):
        raise HTTPException(400, "URL-based enrollment requires HTTPS")
    client_ip = request.client.host if request.client else "unknown"
    cutoff = now() - 3600
    attempts = [value for value in JOIN_ATTEMPTS.get(client_ip, []) if value >= cutoff]
    if len(attempts) >= 20:
        raise HTTPException(429, "Too many enrollment requests")
    attempts.append(now())
    JOIN_ATTEMPTS[client_ip] = attempts
    payload = await request.json()
    info = payload.get("node", {})
    if not isinstance(info, dict) or not info.get("node_id") or not info.get("public_key"):
        raise HTTPException(400, "Invalid joining node identity")
    # Enrollment is unauthenticated until the mesh secret has been delivered.
    # Therefore do not trust a claimed server role or public URL at this stage.
    # The node may advertise those later through the authenticated hello call.
    info = {**info, "role": "client", "public_url": "", "last_seen": now()}
    upsert_peer(info, NODE_ID)
    servers = known_public_servers()
    merge_server_urls([str(item.get("public_url", "")) for item in servers if item.get("public_url")])
    return {
        "mesh_secret": MESH_SECRET_PATH.read_text(encoding="utf-8").strip(),
        "network_id": network_id(),
        "node": local_info(),
        "servers": servers,
        "catalog": catalog(),
    }


@app.post("/api/mesh/hello")
async def api_hello(request: Request):
    sender = await verify_mesh_request(request)
    payload = await request.json()
    info = payload.get("node", {})
    if info.get("node_id") != sender:
        raise HTTPException(400, "Identity mismatch")
    info["last_seen"] = now()
    upsert_peer(info, NODE_ID)
    learned_urls: list[str] = []
    for peer in payload.get("known_servers", [])[:500]:
        upsert_peer(peer, sender)
        if peer.get("role") == "server" and peer.get("public_url"):
            learned_urls.append(str(peer["public_url"]))
    if info.get("role") == "server" and info.get("public_url"):
        learned_urls.append(str(info["public_url"]))
    merge_server_urls(learned_urls)
    since = max(0, int(payload.get("catalog_since", 0)) - 2)
    return {"node": local_info(), "peers": peer_list(False), "servers": known_public_servers(), "catalog": catalog(since), "server_time": now()}


@app.post("/api/mesh/announce")
async def api_announce(request: Request):
    sender = await verify_mesh_request(request)
    announcement = await request.json()
    try:
        fresh = upsert_file(announcement)
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from exc
    if fresh and cfg("role") == "server":
        asyncio.create_task(broadcast_announcement(announcement, sender))
    return {"ok": True, "fresh": fresh}


def cache_usage_bytes() -> int:
    with db() as conn:
        row = conn.execute("SELECT COALESCE(SUM(size),0) AS n FROM local_files WHERE kind='cache'").fetchone()
    return int(row["n"])


@app.put("/api/mesh/cache/{file_id}")
async def api_cache(request: Request, file_id: str):
    sender = await verify_mesh_request(request, streamed=True)
    public_url = str(cfg("public_url", "")).rstrip("/")
    if cfg("role") != "server" or not cfg("auto_accept", True) or not public_url:
        raise HTTPException(403, "This node does not accept cache uploads")
    try:
        metadata_raw = key_b64_decode(request.headers.get("X-Mesh-Metadata", ""))
        announcement = json.loads(metadata_raw)
    except Exception as exc:
        raise HTTPException(400, "Invalid metadata") from exc
    if announcement.get("file_id") != file_id or announcement.get("owner_id") != sender:
        raise HTTPException(400, "Metadata identity mismatch")
    max_bytes = int(cfg("max_upload_mb", 2048)) * 1024 * 1024
    size = int(announcement.get("size", -1))
    if size < 0 or size > max_bytes:
        raise HTTPException(413, "File exceeds configured limit")
    quota = int(cfg("max_cache_gb", 100)) * 1024**3
    if cache_usage_bytes() + size > quota:
        raise HTTPException(507, "Cache quota exceeded")
    category = sanitize_segment(str(announcement.get("category", "Uncategorized")))
    filename = sanitize_segment(str(announcement.get("filename", "file")), "file")
    destination = CACHE_DIR / sanitize_segment(str(announcement.get("owner_id")), "owner") / category / f"{file_id}_{filename}"
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary = TMP_DIR / (secrets.token_hex(12) + ".part")
    digest, total = hashlib.sha256(), 0
    try:
        with temporary.open("wb") as output:
            async for chunk in request.stream():
                total += len(chunk)
                if total > max_bytes:
                    raise HTTPException(413, "File exceeds configured limit")
                digest.update(chunk)
                output.write(chunk)
            output.flush()
            os.fsync(output.fileno())
        if total != size or digest.hexdigest() != announcement.get("sha256") or digest.hexdigest() != request.headers.get("X-Mesh-Body-SHA256"):
            raise HTTPException(400, "File integrity validation failed")
        os.replace(temporary, destination)
    finally:
        with contextlib.suppress(FileNotFoundError):
            temporary.unlink()
    with db() as conn:
        conn.execute(
            "INSERT OR REPLACE INTO local_files VALUES(?,?,?,?,?,?,?,?)",
            (file_id, str(destination), "cache", announcement["owner_id"], category, total, digest.hexdigest(), now()),
        )
    source = {"node_id": NODE_ID, "url": public_url, "kind": "cache"}
    announcement = dict(announcement)
    announcement["sources"] = normalize_sources(list(announcement.get("sources", [])) + [source])
    announcement["event_id"] = str(uuid.uuid4())
    announcement["updated_at"] = now()
    upsert_file(announcement)
    asyncio.create_task(broadcast_announcement(announcement, sender))
    return {"ok": True, "announcement": announcement}


@app.get("/api/files/{file_id}")
async def api_file(request: Request, file_id: str):
    await verify_mesh_request(request)
    with db() as conn:
        row = conn.execute("SELECT path FROM local_files WHERE file_id=?", (file_id,)).fetchone()
    if not row or not Path(row["path"]).is_file():
        raise HTTPException(404, "File is not stored on this source")
    return FileResponse(row["path"], media_type="application/octet-stream")


SYNC_CURSOR: dict[str, int] = {}


async def sync_target(base_url: str) -> None:
    known = [
        {key: peer[key] for key in ("node_id", "name", "role", "public_url", "public_key", "last_seen") if key in peer}
        for peer in peer_list()
        if peer["role"] == "server"
    ]
    result = await mesh_json(
        "POST",
        base_url,
        "/api/mesh/hello",
        {"node": local_info(), "known_servers": known, "catalog_since": SYNC_CURSOR.get(base_url, 0)},
    )
    learned_urls = [base_url]
    remote_node = {**result.get("node", {}), "last_seen": now()}
    upsert_peer(remote_node, base_url)
    if remote_node.get("role") == "server" and remote_node.get("public_url"):
        learned_urls.append(str(remote_node["public_url"]))
    for peer in [*result.get("peers", [])[:1000], *result.get("servers", [])[:1000]]:
        upsert_peer(peer, base_url)
        if peer.get("role") == "server" and peer.get("public_url"):
            learned_urls.append(str(peer["public_url"]))
    merge_server_urls(learned_urls)
    SYNC_CURSOR[base_url] = int(result.get("server_time", now()))
    for item in result.get("catalog", [])[:10000]:
        try:
            item = dict(item)
            item["event_id"] = str(uuid.uuid4())
            upsert_file(item)
        except Exception as exc:
            LOG.debug("Ignored bad catalog item: %s", exc)


async def maintenance_worker() -> None:
    cycle = 0
    while True:
        try:
            cycle += 1
            targets = {str(value).rstrip("/") for value in cfg("bootstrap_servers", []) if value}
            targets.update(
                peer["public_url"].rstrip("/")
                for peer in peer_list(False)
                if peer["role"] == "server" and peer.get("public_url")
            )
            targets.discard(str(cfg("public_url", "")).rstrip("/"))
            semaphore = asyncio.Semaphore(6)

            async def one(url: str) -> None:
                async with semaphore:
                    try:
                        await sync_target(url)
                    except Exception as exc:
                        LOG.debug("Sync with %s failed: %s", url, exc)

            await asyncio.gather(*(one(url) for url in targets), return_exceptions=True)
            if cycle % 10 == 0 and int(cfg("replication_factor", 2)) > 0:
                with db() as conn:
                    local_rows = conn.execute(
                        "SELECT * FROM local_files WHERE kind='shared' AND owner_id=?",
                        (NODE_ID,),
                    ).fetchall()
                for row in local_rows:
                    record = file_record(row["file_id"])
                    if record and Path(row["path"]).is_file():
                        await replicate_local_file(row["file_id"], Path(row["path"]), record)
            with db() as conn:
                conn.execute("DELETE FROM seen_events WHERE seen_at<?", (now() - 86400,))
                conn.execute("DELETE FROM seen_nonces WHERE seen_at<?", (now() - MAX_SKEW * 2,))
                conn.execute("DELETE FROM peers WHERE last_seen<? AND role!='server'", (now() - 7 * 86400,))
        except Exception:
            LOG.exception("Maintenance cycle failed")
        await asyncio.sleep(int(cfg("sync_interval_seconds", 30)))


@app.on_event("startup")
async def startup() -> None:
    init_db()
    if cfg("role") != "server" and cfg("public_url", ""):
        save_settings({"public_url": ""})
    merge_server_urls([])
    app.state.worker = asyncio.create_task(maintenance_worker())
    LOG.info("%s %s started as %s node %s", APP_NAME, APP_VERSION, cfg("role", "client"), NODE_ID)


@app.on_event("shutdown")
async def shutdown() -> None:
    task = getattr(app.state, "worker", None)
    if task:
        task.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await task
PYAPP
}

write_operations_doc() {
  cat >"$ETC_DIR/OPERATIONS.md" <<EOF
# $PRODUCT_NAME operations

## Access

The service listens on plain HTTP on all interfaces at TCP port $PORT. The
installer prints a one-time setup URL for creating the first GUI password.

## Joining the mesh

A client does not need a public URL. In **Settings**, enter one public server's
HTTPS URL and select **Connect and synchronize**. The public server enrolls the
node, supplies the mesh authentication secret over HTTPS, and returns every
public server it currently knows. Each later synchronization merges newly
learned server URLs without duplicates.

Public servers must configure their externally reachable HTTPS URL in the GUI.
They can disable **Allow new nodes to join using this server's URL** after all
intended nodes have joined. URL-only enrollment is intentionally convenient but
means anyone who knows an enrollment-enabled URL can request membership.

## File announcements

Remote announcements first appear in **Pending file announcements**. Selecting
**Accept** starts a background transfer to:

    $DATA_DIR/Downloads/<category>/<owner-id>/

The browser download button is displayed only after the local copy is complete
and its size and SHA-256 digest have been verified. Selecting **Decline** keeps
the announcement in a separate declined list without downloading it. A public
server that accepts a file locally announces itself as another available source.

## TLS and Cloudflare Tunnel

$PRODUCT_NAME does not generate or terminate TLS. It serves HTTP on port $PORT.
Use Cloudflare Tunnel or a reverse proxy for public HTTPS, for example:

    service: http://127.0.0.1:$PORT

Enter the resulting HTTPS hostname only on nodes configured as public servers.
Clients never need or advertise a public URL.

## Service management

    sudo systemctl status meshshare
    sudo systemctl restart meshshare
    sudo journalctl -u meshshare -f

## Storage

- Shared files: $DATA_DIR/Shared
- Accepted downloads: $DATA_DIR/Downloads/<category>/<owner-id>/
- Public-server cache: $DATA_DIR/Cache
- SQLite metadata: $DATA_DIR/meshshare.db
- GUI settings: $SETTINGS_PATH

## Updating

    sudo ./xsukax-meshshare.sh install

Reinstallation updates the application while preserving identity, password,
mesh membership, server list, file decisions, downloads, and shared data.

## Uninstallation

    sudo ./xsukax-meshshare.sh uninstall

Uninstallation is destructive and removes the service, application, identity,
mesh credentials, metadata, cache, shared files, accepted downloads, and only
the firewall rule recorded as having been created by the installer.
EOF
}

write_systemd_unit() {
  cat >"$UNIT_PATH" <<EOF
[Unit]
Description=$PRODUCT_NAME
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$APP_USER
Group=$APP_GROUP
WorkingDirectory=$APP_ROOT
Environment=MESHSHARE_CONFIG=$CONFIG_PATH
Environment=PYTHONUNBUFFERED=1
ExecStart=$APP_ROOT/venv/bin/uvicorn app:app --host 0.0.0.0 --port $PORT --proxy-headers --forwarded-allow-ips=127.0.0.1
Restart=on-failure
RestartSec=5
TimeoutStopSec=30
UMask=0077
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectKernelLogs=true
ProtectControlGroups=true
ProtectClock=true
ProtectHostname=true
ProtectProc=invisible
ProcSubset=pid
RestrictSUIDSGID=true
RestrictRealtime=true
LockPersonality=true
MemoryDenyWriteExecute=true
CapabilityBoundingSet=
AmbientCapabilities=
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
SystemCallArchitectures=native
ReadWritePaths=$DATA_DIR
ReadOnlyPaths=$APP_ROOT $ETC_DIR

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}

deploy_runtime() {
  write_requirements
  write_python_app

  # Remove bytecode from prior releases so Python cannot load a stale embedded GUI.
  find "$APP_ROOT" -type d -name __pycache__ -prune -exec rm -rf {} + 2>/dev/null || true
  find "$APP_ROOT" -type f \( -name '*.pyc' -o -name '*.pyo' \) -delete 2>/dev/null || true

  if [[ ! -x "$APP_ROOT/venv/bin/python" ]]; then
    python3 -m venv "$APP_ROOT/venv"
  fi

  "$APP_ROOT/venv/bin/python" -m pip install --disable-pip-version-check --upgrade pip setuptools wheel
  if [[ -f "$APP_ROOT/requirements.lock" ]]; then
    if ! "$APP_ROOT/venv/bin/python" -m pip install --disable-pip-version-check -r "$APP_ROOT/requirements.lock"; then
      warn "The previous dependency lock was unusable; resolving supported versions again."
      rm -f "$APP_ROOT/requirements.lock"
    fi
  fi
  # Always enforce the supported ranges in requirements.in. This also upgrades a
  # version-1 environment whose old lock file installed successfully but is stale.
  "$APP_ROOT/venv/bin/python" -m pip install --disable-pip-version-check -r "$APP_ROOT/requirements.in"
  "$APP_ROOT/venv/bin/python" -m pip freeze >"$APP_ROOT/requirements.lock"

  "$APP_ROOT/venv/bin/python" -m py_compile "$APP_ROOT/app.py"
  chown -R root:root "$APP_ROOT"
  chmod 0755 "$APP_ROOT" "$APP_ROOT/app.py"
}

fix_permissions() {
  chown -R "$APP_USER:$APP_GROUP" "$DATA_DIR"
  chmod 0750 "$DATA_DIR" "$DATA_DIR/Shared" "$DATA_DIR/Downloads" "$DATA_DIR/Cache" "$DATA_DIR/tmp" "$SECRETS_DIR"
  chmod 0600 "$SETTINGS_PATH" "$SECRETS_DIR"/* 2>/dev/null || true
  [[ -f "$SECRETS_DIR/node_public.pem" ]] && chmod 0644 "$SECRETS_DIR/node_public.pem"

  chown -R root:"$APP_GROUP" "$ETC_DIR"
  chmod 0750 "$ETC_DIR"
  chmod 0640 "$CONFIG_PATH" "$ETC_DIR/OPERATIONS.md"
}

install_self() {
  if [[ "$(readlink -f "$0")" != "$(readlink -m "$CTL_PATH")" ]]; then
    install -o root -g root -m 0755 "$0" "$CTL_PATH"
  else
    chmod 0755 "$CTL_PATH"
  fi
  rm -f "$LEGACY_CTL_PATH"
}

open_firewall() {
  local state="$DATA_DIR/firewall.state"
  [[ -s "$state" ]] && return 0

  if command_exists ufw && ufw status 2>/dev/null | grep -qi '^Status: active'; then
    if ufw status | grep -Eq "(^|[[:space:]])${PORT}/tcp([[:space:]]|$)"; then
      printf 'preexisting\n' >"$state"
    else
      ufw allow "$PORT/tcp" comment 'xsukax MeshShare' >/dev/null
      printf 'ufw\n' >"$state"
      log "Opened TCP $PORT in UFW."
    fi
  elif command_exists firewall-cmd && systemctl is-active --quiet firewalld; then
    if firewall-cmd --permanent --query-port="$PORT/tcp" >/dev/null; then
      printf 'preexisting\n' >"$state"
    else
      firewall-cmd --permanent --add-port="$PORT/tcp" >/dev/null
      firewall-cmd --reload >/dev/null
      printf 'firewalld\n' >"$state"
      log "Opened TCP $PORT in firewalld."
    fi
  elif command_exists iptables; then
    if iptables -C INPUT -p tcp --dport "$PORT" -m comment --comment 'xsukax MeshShare' -j ACCEPT 2>/dev/null; then
      printf 'preexisting\n' >"$state"
    else
      iptables -I INPUT -p tcp --dport "$PORT" -m comment --comment 'xsukax MeshShare' -j ACCEPT
      printf 'iptables\n' >"$state"
      warn "Added a runtime iptables rule for TCP $PORT. Persistence depends on the host's firewall tooling."
    fi
  else
    printf 'unsupported\n' >"$state"
    warn "No supported active firewall manager was detected. Confirm TCP $PORT access manually if needed."
  fi
  chown "$APP_USER:$APP_GROUP" "$state"
  chmod 0600 "$state"
}

close_firewall() {
  local state="$DATA_DIR/firewall.state" kind=""
  [[ -r "$state" ]] || return 0
  kind="$(cat "$state")"
  case "$kind" in
    ufw)
      command_exists ufw && ufw --force delete allow "$PORT/tcp" >/dev/null 2>&1 || true
      ;;
    firewalld)
      if command_exists firewall-cmd; then
        firewall-cmd --permanent --remove-port="$PORT/tcp" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
      fi
      ;;
    iptables)
      command_exists iptables && iptables -D INPUT -p tcp --dport "$PORT" -m comment --comment 'xsukax MeshShare' -j ACCEPT 2>/dev/null || true
      ;;
    preexisting|unsupported|"") ;;
    *) warn "Unknown firewall state '$kind'; no firewall rule was removed." ;;
  esac
  rm -f "$state"
}

remove_legacy_runtime_artifacts() {
  # Older test builds used these names. They are specific to this application.
  local legacy_unit
  for legacy_unit in xsukax-meshshare.service meshshare-app.service; do
    systemctl disable --now "$legacy_unit" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/$legacy_unit"
  done
  rm -rf /opt/xsukax-meshshare
  rm -f /usr/local/bin/meshsharectl /usr/local/bin/xsukax-meshshare
  systemctl daemon-reload
}

ensure_port_is_free() {
  local listeners=""
  if command_exists ss; then
    listeners="$(ss -H -ltnp "sport = :$PORT" 2>/dev/null || true)"
  elif command_exists lsof; then
    listeners="$(lsof -nP -iTCP:"$PORT" -sTCP:LISTEN 2>/dev/null || true)"
  fi
  if [[ -n "$listeners" ]]; then
    printf '%s\n' "$listeners" >&2
    die "TCP port $PORT is already owned by another process. Stop that process, then run this downloaded installer again."
  fi
}

show_setup_information() {
  local token="" primary_ip=""
  if [[ -r "$SECRETS_DIR/setup.token" ]]; then
    token="$(cat "$SECRETS_DIR/setup.token")"
  fi
  primary_ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"

  printf '\n%s is running.\n' "$PRODUCT_NAME"
  if [[ -n "$token" ]]; then
    printf '\nFirst-use setup URL:\n  http://127.0.0.1:%s/setup?token=%s\n' "$PORT" "$token"
    [[ -n "$primary_ip" ]] && printf '  http://%s:%s/setup?token=%s\n' "$primary_ip" "$PORT" "$token"
  else
    printf '\nWeb interface:\n  http://127.0.0.1:%s\n' "$PORT"
    [[ -n "$primary_ip" ]] && printf '  http://%s:%s\n' "$primary_ip" "$PORT"
  fi
  cat <<EOF

TLS certificates are not generated or managed. For Cloudflare Tunnel, proxy to:
  http://127.0.0.1:$PORT

Configure the role in the GUI. Clients join by entering one public server HTTPS
URL; only public servers configure a public URL. Server lists then synchronize
automatically without duplicates.

Service status:
  sudo systemctl status meshshare
Logs:
  sudo journalctl -u meshshare -f
EOF
}

cmd_install() {
  require_root
  require_systemd
  install_packages
  check_python

  # Stop the currently installed release before replacing its embedded source.
  systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
  remove_legacy_runtime_artifacts
  ensure_port_is_free

  ensure_service_account
  initialize_state
  deploy_runtime
  write_operations_doc
  fix_permissions
  install_self
  write_systemd_unit
  open_firewall

  systemctl enable "$SERVICE_NAME" >/dev/null
  systemctl restart "$SERVICE_NAME"
  if ! systemctl is-active --quiet "$SERVICE_NAME"; then
    systemctl --no-pager --full status "$SERVICE_NAME" || true
    journalctl -u "$SERVICE_NAME" -n 80 --no-pager || true
    die "The service did not start. Review the status and journal output above."
  fi

  log "Installed/updated $PRODUCT_NAME $TOOL_VERSION."
  show_setup_information
}

cmd_uninstall() {
  require_root
  require_systemd

  cat <<EOF
WARNING: This permanently deletes $PRODUCT_NAME, including all shared files,
downloads, cached files, settings, credentials, identity keys, and metadata.
EOF
  if [[ -t 0 ]]; then
    read -r -p 'Type REMOVE to continue: ' confirmation
    [[ "$confirmation" == "REMOVE" ]] || die "Uninstallation cancelled."
  elif [[ "${XSUKAX_MESHSHARE_CONFIRM:-}" != "REMOVE" ]]; then
    die "Non-interactive uninstall requires XSUKAX_MESHSHARE_CONFIRM=REMOVE."
  fi

  systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1 || true
  remove_legacy_runtime_artifacts
  close_firewall
  rm -f "$UNIT_PATH"
  rm -rf /etc/systemd/system/meshshare.service.d
  systemctl daemon-reload
  systemctl reset-failed "$SERVICE_NAME" >/dev/null 2>&1 || true

  rm -rf "$APP_ROOT" "$ETC_DIR" "$DATA_DIR"
  rm -f "$CTL_PATH" "$LEGACY_CTL_PATH"

  if id "$APP_USER" >/dev/null 2>&1; then
    userdel "$APP_USER" >/dev/null 2>&1 || true
  fi
  if getent group "$APP_GROUP" >/dev/null 2>&1; then
    groupdel "$APP_GROUP" >/dev/null 2>&1 || true
  fi

  log "$PRODUCT_NAME was completely uninstalled."
}

main() {
  local command="${1:-help}"
  shift || true
  case "$command" in
    install)
      (($# == 0)) || die "The install command accepts no options. Configure the application in its web GUI."
      cmd_install
      ;;
    uninstall)
      (($# == 0)) || die "The uninstall command accepts no options."
      cmd_uninstall
      ;;
    help|-h|--help)
      (($# == 0)) || die "Unexpected arguments."
      usage
      ;;
    *)
      usage
      die "Unknown command: $command"
      ;;
  esac
}

main "$@"
