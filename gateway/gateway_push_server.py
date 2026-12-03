#!/usr/bin/env python3
"""Lightweight HTTP Push Receiver for NeoServer Custom Metrics Gateway Mode.

Accepts metrics pushed by Windows hosts, NAS devices, IoT/routers, or custom agents:
  POST /api/v1/metrics/<slug>
    Authorization: Bearer <token>
    Content-Type: application/json

Key guarantees:
- Hot-reloads BOTH targets.tsv (slug allowlist) and tokens.tsv (per-target Bearer
  tokens) automatically whenever file mtime_ns or size changes — ZERO restarts needed
  when adding, renaming, or revoking targets.
- Validates every payload against NeoServer Custom Metrics JSON v1 BEFORE atomically
  replacing <cache_dir>/<slug>.json. Never overwrites a healthy cache with invalid data.
"""

from __future__ import annotations

import argparse
import hmac
import json
import os
import re
import sys
import tempfile
import threading
import time
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Dict, Optional, Set, Tuple

# Ensure sibling validator module is importable
_ROOT_DIR = Path(__file__).resolve().parent.parent
_VALIDATOR_DIR = _ROOT_DIR / "validator"
if str(_VALIDATOR_DIR) not in sys.path:
    sys.path.insert(0, str(_VALIDATOR_DIR))

import validate_metrics  # type: ignore

SLUG_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}$")
MAX_BODY_BYTES = validate_metrics.MAX_PAYLOAD_BYTES


def _file_sig(path: Path) -> Optional[Tuple[int, int, int]]:
    """Return (inode, mtime_ns, size) signature for reliable hot-reload detection."""
    try:
        st = path.stat()
        return (st.st_ino, st.st_mtime_ns, st.st_size)
    except OSError:
        return None


def load_slugs_from_targets(targets_file: Path) -> Set[str]:
    slugs: Set[str] = set()
    try:
        for line in targets_file.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) >= 2 and parts[1].strip():
                slugs.add(parts[1].strip())
    except OSError:
        pass
    return slugs


def load_tokens_file(tokens_file: Path) -> Dict[str, str]:
    tokens: Dict[str, str] = {}
    try:
        for line in tokens_file.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t") if "\t" in line else line.split(":", 1)
            if len(parts) >= 2:
                slug = parts[0].strip()
                tok = parts[1].strip()
                if slug and tok:
                    tokens[slug] = tok
    except OSError:
        pass
    return tokens


class GatewayState:
    def __init__(
        self,
        cache_dir: Path,
        global_token: Optional[str],
        tokens_file: Optional[Path],
        targets_file: Optional[Path] = None,
        reject_backwards_ts: bool = False,
    ) -> None:
        self.cache_dir = cache_dir
        self.global_token = global_token
        self.tokens_file = tokens_file
        self.targets_file = targets_file
        self.reject_backwards_ts = reject_backwards_ts
        self._lock = threading.Lock()
        self._config_lock = threading.Lock()
        self._last_ts: Dict[str, float] = {}

        # Hot-reload caches keyed by (inode, mtime_ns, size)
        self._targets_sig: Optional[Tuple[int, int, int]] = None
        self._targets_slugs: Set[str] = set()
        self._tokens_sig: Optional[Tuple[int, int, int]] = None
        self._tokens_map: Dict[str, str] = {}

        self.cache_dir.mkdir(parents=True, exist_ok=True)

    def get_allowed_slugs(self) -> Optional[Set[str]]:
        """Hot-reload allowed slugs from targets_file whenever inode/mtime_ns/size changes."""
        if not self.targets_file:
            return None
        with self._config_lock:
            sig = _file_sig(self.targets_file)
            if sig is None:
                self._targets_sig = None
                self._targets_slugs = set()
                return set()
            if sig != self._targets_sig:
                self._targets_slugs = load_slugs_from_targets(self.targets_file)
                self._targets_sig = sig
            return set(self._targets_slugs)

    def _get_per_target_tokens(self) -> Dict[str, str]:
        """Hot-reload per-target tokens from tokens_file whenever inode/mtime_ns/size changes."""
        if not self.tokens_file:
            return {}
        with self._config_lock:
            sig = _file_sig(self.tokens_file)
            if sig is None:
                self._tokens_sig = None
                self._tokens_map = {}
                return {}
            if sig != self._tokens_sig:
                self._tokens_map = load_tokens_file(self.tokens_file)
                self._tokens_sig = sig
            return dict(self._tokens_map)

    def is_slug_allowed(self, slug: str) -> bool:
        allowed = self.get_allowed_slugs()
        if allowed is None:
            return True
        return slug in allowed

    def is_authorized(self, slug: str, auth_header: Optional[str]) -> bool:
        if not auth_header or not auth_header.startswith("Bearer "):
            return False
        presented = auth_header[7:].strip()
        if not presented:
            return False
        per_target = self._get_per_target_tokens()
        if slug in per_target:
            return hmac.compare_digest(presented, per_target[slug])
        if self.global_token:
            return hmac.compare_digest(presented, self.global_token)
        return False

    def publish(self, slug: str, raw: bytes) -> Dict[str, Any]:
        with self._lock:
            prev_ts = self._last_ts.get(slug)
            ok, errors, warnings = validate_metrics.validate_bytes(raw, prev_timestamp=prev_ts)
            if not ok:
                return {
                    "ok": False,
                    "status": HTTPStatus.UNPROCESSABLE_ENTITY,
                    "errors": errors,
                    "warnings": warnings,
                }

            parsed = json.loads(raw.decode("utf-8"))
            ts = float(parsed["timestamp"])
            if self.reject_backwards_ts and prev_ts is not None and ts < prev_ts:
                return {
                    "ok": False,
                    "status": HTTPStatus.CONFLICT,
                    "errors": [f"metrics.timestamp moved backwards ({ts} < {prev_ts})"],
                    "warnings": warnings,
                }

            target_path = self.cache_dir / f"{slug}.json"
            fd, tmp_path = tempfile.mkstemp(prefix=f".{slug}.json.tmp.", dir=str(self.cache_dir))
            try:
                with os.fdopen(fd, "wb") as fh:
                    fh.write(raw)
                    if not raw.endswith(b"\n"):
                        fh.write(b"\n")
                    fh.flush()
                    os.fsync(fh.fileno())
                os.chmod(tmp_path, 0o644)
                os.replace(tmp_path, target_path)
            except Exception as exc:
                try:
                    os.unlink(tmp_path)
                except OSError:
                    pass
                return {
                    "ok": False,
                    "status": HTTPStatus.INTERNAL_SERVER_ERROR,
                    "errors": [str(exc)],
                    "warnings": [],
                }

            self._last_ts[slug] = ts
            return {
                "ok": True,
                "status": HTTPStatus.OK,
                "bytes": len(raw),
                "timestamp": ts,
                "warnings": warnings,
            }

    def health(self) -> Dict[str, Any]:
        now = time.time()
        targets: Dict[str, Any] = {}
        for f in sorted(self.cache_dir.glob("*.json")):
            st = f.stat()
            slug = f.stem
            targets[slug] = {
                "bytes": st.st_size,
                "ageSeconds": round(max(0.0, now - st.st_mtime), 1),
                "lastTimestamp": self._last_ts.get(slug),
            }
        allowed = self.get_allowed_slugs()
        body: Dict[str, Any] = {
            "status": "ok",
            "hotReload": True,
            "cacheDir": str(self.cache_dir),
            "targets": targets,
        }
        if allowed is not None:
            body["registeredSlugs"] = sorted(allowed)
        return body


def make_handler(state: GatewayState):
    class PushHandler(BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args: Any) -> None:
            sys.stderr.write(f"[gateway-push] {self.address_string()} - {fmt % args}\n")

        def _send_json(self, status: int, body: Dict[str, Any], close: bool = False) -> None:
            data = (json.dumps(body, ensure_ascii=False) + "\n").encode("utf-8")
            if close:
                self.close_connection = True
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            if close:
                self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self) -> None:  # noqa: N802
            if self.path == "/healthz":
                self._send_json(HTTPStatus.OK, state.health())
            else:
                self._send_json(HTTPStatus.NOT_FOUND, {"error": "not found"})

        def do_POST(self) -> None:  # noqa: N802
            prefix = "/api/v1/metrics/"
            if not self.path.startswith(prefix):
                self._send_json(HTTPStatus.NOT_FOUND, {"error": "use POST /api/v1/metrics/<slug>"})
                return

            slug = self.path[len(prefix):].split("?", 1)[0]
            if not SLUG_RE.match(slug):
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": "invalid target slug"})
                return

            if not state.is_slug_allowed(slug):
                self._send_json(HTTPStatus.NOT_FOUND, {"error": f"unregistered target slug: {slug}"})
                return

            if not state.is_authorized(slug, self.headers.get("Authorization")):
                self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "invalid or missing bearer token"})
                return

            cl_header = self.headers.get("Content-Length")
            if cl_header is None or not cl_header.isdigit():
                self._send_json(HTTPStatus.LENGTH_REQUIRED, {"error": "Content-Length header required"})
                return

            length = int(cl_header)
            if length <= 0:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": "empty body"})
                return
            if length > MAX_BODY_BYTES:
                self._send_json(
                    HTTPStatus.REQUEST_ENTITY_TOO_LARGE,
                    {"error": f"payload {length} bytes exceeds 2 MiB NeoServer limit"},
                    close=True,
                )
                return

            raw = self.rfile.read(length)
            result = state.publish(slug, raw)
            status = result.pop("status")
            self._send_json(status, result)

    return PushHandler


def create_server(
    host: str,
    port: int,
    cache_dir: Path,
    global_token: Optional[str] = None,
    tokens_file: Optional[Path] = None,
    targets_file: Optional[Path] = None,
    reject_backwards_ts: bool = False,
) -> ThreadingHTTPServer:
    state = GatewayState(
        cache_dir=cache_dir,
        global_token=global_token,
        tokens_file=tokens_file,
        targets_file=targets_file,
        reject_backwards_ts=reject_backwards_ts,
    )
    return ThreadingHTTPServer((host, port), make_handler(state))


def main(argv: Optional[list] = None) -> int:
    parser = argparse.ArgumentParser(
        description="NeoServer Custom Metrics Gateway HTTP Push Receiver (Hot-Reload Enabled)."
    )
    parser.add_argument("--host", default="127.0.0.1", help="Bind address (default: 127.0.0.1).")
    parser.add_argument("--port", type=int, default=9108, help="Listen port (default: 9108).")
    parser.add_argument(
        "--cache-dir",
        default="/var/lib/neoserver-metrics/targets",
        help="Target cache directory.",
    )
    parser.add_argument(
        "--token",
        default=os.environ.get("NEOSERVER_PUSH_TOKEN"),
        help="Global Bearer token (or env NEOSERVER_PUSH_TOKEN).",
    )
    parser.add_argument(
        "--tokens-file",
        default=None,
        help="Optional per-target tokens file (slug<TAB>token per line, hot-reloaded).",
    )
    parser.add_argument(
        "--targets-file",
        default=None,
        help="Optional targets.tsv to restrict allowed slugs (hot-reloaded).",
    )
    parser.add_argument(
        "--reject-backwards-ts",
        action="store_true",
        help="Return 409 Conflict if timestamp moves backwards.",
    )
    args = parser.parse_args(argv)

    if not args.token and not args.tokens_file:
        print("ERROR: provide --token (NEOSERVER_PUSH_TOKEN) or --tokens-file.", file=sys.stderr)
        return 2

    srv = create_server(
        host=args.host,
        port=args.port,
        cache_dir=Path(args.cache_dir),
        global_token=args.token,
        tokens_file=Path(args.tokens_file) if args.tokens_file else None,
        targets_file=Path(args.targets_file) if args.targets_file else None,
        reject_backwards_ts=args.reject_backwards_ts,
    )
    sys.stderr.write(
        f"[gateway-push] listening on http://{args.host}:{args.port} -> {args.cache_dir} (hot-reload enabled)\n"
    )
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
