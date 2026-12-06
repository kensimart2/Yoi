from __future__ import annotations

import collections
import datetime as _dt
import html
import http.server
import json
import logging
import mimetypes
import os
import platform
import socket
import threading
import time
from pathlib import Path
from typing import Any, Callable


BASE_DIR = Path(__file__).resolve().parent
DIST_DIR = BASE_DIR / "dist"
LUNE_BIN = BASE_DIR / ".tools" / "lune-0.10.5" / "lune"

SERVER_PORT = 3000 if os.environ.get("PORT") == "8080" else int(os.environ.get("PORT", "3000"))
BANNER = "kenV1 | envlogger"
HEALTH_PASS = b"OK"
HEALTH_FAIL = b"FAIL"

_start_time = time.time()
_state_lock = threading.Lock()
_servers: list[http.server.ThreadingHTTPServer] = []
_server_threads: list[threading.Thread] = []
_bot_alive = threading.Event()
_stop_event = threading.Event()

_log_seq = 0
_logs: collections.deque[dict[str, Any]] = collections.deque(maxlen=150)

_runtime_state: dict[str, Any] = {
    "bot_enabled": True,
    "bot_state": "starting",
    "bot_pid": None,
    "bot_started_at": None,
    "restart_count": 0,
    "token_configured": bool(os.environ.get("DISCORD_TOKEN", "").strip()),
    "token_source": "secrets" if os.environ.get("DISCORD_TOKEN", "").strip() else "none",
    "token_preview": None,
    "bot_user": None,
    "last_error": None,
    "last_action": None,
    "last_action_at": None,
}

_control_handlers: dict[str, Callable[..., dict[str, Any]]] = {}

logging.basicConfig(
    level=os.environ.get("LOG_LEVEL", "INFO").upper(),
    format="[KeepAlive] %(asctime)s %(levelname)s %(message)s",
    datefmt="%H:%M:%S",
)
log = logging.getLogger("keep_alive")

mimetypes.add_type("application/javascript", ".js")
mimetypes.add_type("application/javascript", ".mjs")
mimetypes.add_type("text/css", ".css")
mimetypes.add_type("image/svg+xml", ".svg")


def _now_utc() -> str:
    return _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _uptime_seconds() -> int:
    return max(0, int(time.time() - _start_time))


def _memory_mb() -> int:
    try:
        with open("/proc/self/status", encoding="utf-8") as handle:
            for line in handle:
                if line.startswith("VmRSS:"):
                    return int(line.split()[1]) // 1024
    except (OSError, ValueError):
        pass
    return 0


def _lune_ready() -> bool:
    return LUNE_BIN.is_file() and os.access(LUNE_BIN, os.X_OK)


def append_log(message: str, source: str = "supervisor", level: str = "info") -> None:
    global _log_seq
    text = str(message).rstrip()
    if not text:
        return
    with _state_lock:
        _log_seq += 1
        _logs.append(
            {
                "id": _log_seq,
                "ts": _now_utc(),
                "source": source,
                "level": level,
                "message": text,
            }
        )


def clear_logs() -> None:
    with _state_lock:
        _logs.clear()


def update_bot_state(**fields: Any) -> None:
    with _state_lock:
        _runtime_state.update(fields)


def register_control_handlers(
    *,
    on_toggle: Callable[[bool | None], dict[str, Any]] | None = None,
    on_start: Callable[[], dict[str, Any]] | None = None,
    on_stop: Callable[[], dict[str, Any]] | None = None,
    on_restart: Callable[[], dict[str, Any]] | None = None,
    on_set_token: Callable[[str], dict[str, Any]] | None = None,
) -> None:
    with _state_lock:
        _control_handlers.clear()
        if on_toggle is not None:
            _control_handlers["toggle"] = on_toggle
        if on_start is not None:
            _control_handlers["start"] = on_start
        if on_stop is not None:
            _control_handlers["stop"] = on_stop
        if on_restart is not None:
            _control_handlers["restart"] = on_restart
        if on_set_token is not None:
            _control_handlers["set_token"] = on_set_token


def _default_toggle(desired: bool | None = None) -> dict[str, Any]:
    with _state_lock:
        next_enabled = (not _runtime_state["bot_enabled"]) if desired is None else bool(desired)
        _runtime_state["bot_enabled"] = next_enabled
        _runtime_state["bot_state"] = "starting" if next_enabled else "stopped"
        _runtime_state["last_action"] = "Nyalakan Bot" if next_enabled else "Matikan Bot"
        _runtime_state["last_action_at"] = _now_utc()
        if not next_enabled:
            _runtime_state["bot_pid"] = None
            _runtime_state["bot_started_at"] = None
            _bot_alive.clear()
    append_log(
        f"Bot toggled {'ON' if next_enabled else 'OFF'} (standalone mode).",
        source="supervisor",
        level="info",
    )
    return _status_payload()


def _default_restart() -> dict[str, Any]:
    with _state_lock:
        _runtime_state["bot_enabled"] = True
        _runtime_state["bot_state"] = "restarting"
        _runtime_state["restart_count"] = int(_runtime_state.get("restart_count", 0)) + 1
        _runtime_state["last_action"] = "Restart Bot"
        _runtime_state["last_action_at"] = _now_utc()
    append_log("Bot restart requested (standalone mode).", source="supervisor", level="info")
    return _status_payload()


def mask_token(token: str) -> str | None:
    cleaned = token.strip()
    if not cleaned:
        return None
    if len(cleaned) >= 8:
        return f"••••{cleaned[-4:]}"
    return "••••"


def _default_set_token(token: str) -> dict[str, Any]:
    cleaned = token.strip()
    with _state_lock:
        _runtime_state["token_configured"] = bool(cleaned)
        _runtime_state["token_source"] = "dotenv" if cleaned else "none"
        _runtime_state["token_preview"] = mask_token(cleaned)
        _runtime_state["last_action"] = "Simpan DISCORD_TOKEN" if cleaned else "Hapus DISCORD_TOKEN"
        _runtime_state["last_action_at"] = _now_utc()
    append_log(
        "DISCORD_TOKEN diperbarui (standalone mode)." if cleaned else "DISCORD_TOKEN dihapus (standalone mode).",
        source="supervisor",
        level="info",
    )
    return _status_payload()


def _invoke_control(action: str, arg: Any = None) -> dict[str, Any]:
    with _state_lock:
        handler = _control_handlers.get(action)
    if handler is not None:
        if action in {"toggle", "set_token"}:
            return handler(arg)
        return handler()
    if action == "toggle":
        return _default_toggle(arg)
    if action == "start":
        return _default_toggle(True)
    if action == "stop":
        return _default_toggle(False)
    if action == "restart":
        return _default_restart()
    if action == "set_token":
        return _default_set_token(str(arg or ""))
    return _status_payload()


def _status_payload() -> dict[str, Any]:
    with _state_lock:
        alive = _bot_alive.is_set()
        state_copy = dict(_runtime_state)
        logs_copy = list(_logs)

    bot_started_at = state_copy.get("bot_started_at")
    bot_uptime_s = max(0, int(time.time() - bot_started_at)) if isinstance(bot_started_at, (int, float)) else 0
    bot_state = str(state_copy.get("bot_state") or ("ok" if alive else "starting"))
    if alive and bot_state in {"starting", "restarting"}:
        bot_state = "online"

    return {
        "status": "ok" if alive else bot_state,
        "bot_enabled": bool(state_copy.get("bot_enabled", True)),
        "bot_alive": alive,
        "bot_state": bot_state,
        "bot_pid": state_copy.get("bot_pid"),
        "bot_uptime_s": bot_uptime_s,
        "supervisor_pid": os.getpid(),
        "uptime_s": _uptime_seconds(),
        "pid": os.getpid(),
        "restart_count": int(state_copy.get("restart_count", 0)),
        "token_configured": bool(state_copy.get("token_configured", False)),
        "token_source": state_copy.get("token_source", "none"),
        "token_preview": state_copy.get("token_preview"),
        "bot_user": state_copy.get("bot_user"),
        "last_error": state_copy.get("last_error"),
        "last_action": state_copy.get("last_action"),
        "last_action_at": state_copy.get("last_action_at"),
        "hostname": socket.gethostname(),
        "platform": f"{platform.system()} {platform.release()}",
        "python": platform.python_version(),
        "memory_mb": _memory_mb(),
        "lune_ready": _lune_ready(),
        "server_time_utc": _now_utc(),
        "logs": logs_copy,
    }


_PAGE_STYLE = """
<style>
body{background:#0d0d0d;color:#e0e0e0;font-family:system-ui,sans-serif;padding:2rem}
h1{color:#ff9900}.ok{color:#44ff88}.starting{color:#ffcc00}
table{border-collapse:collapse;max-width:720px;width:100%}
td,th{border:1px solid #333;padding:.5rem;text-align:left}
th{color:#ff9900;background:#1a1a1a}
</style>
"""


def _status_page() -> bytes:
    data = _status_payload()
    rows = "".join(
        f"<tr><th>{html.escape(str(key))}</th><td class='{html.escape(str(value)) if key == 'status' else ''}'>{html.escape(str(value))}</td></tr>"
        for key, value in data.items()
        if key != "logs"
    )
    return (
        "<!doctype html><html><head><meta charset='utf-8'>"
        f"<title>{html.escape(BANNER)}</title>{_PAGE_STYLE}</head><body>"
        f"<h1>{html.escape(BANNER)}</h1><table>{rows}</table>"
        "</body></html>"
    ).encode("utf-8")


def _resolve_static_asset(req_path: str) -> tuple[bytes, str] | None:
    if not DIST_DIR.is_dir():
        return None
    rel = req_path.lstrip("/")
    dist_root = DIST_DIR.resolve()
    if rel:
        candidate = (dist_root / rel).resolve()
        try:
            candidate.relative_to(dist_root)
        except ValueError:
            return None
        if candidate.is_file():
            ctype, _ = mimetypes.guess_type(str(candidate))
            return candidate.read_bytes(), ctype or "application/octet-stream"
        # Missing file with extension should 404 rather than serve HTML
        if "." in Path(rel).name:
            return None
    index_file = dist_root / "index.html"
    if index_file.is_file():
        return index_file.read_bytes(), "text/html; charset=utf-8"
    return None


class _HealthHandler(http.server.BaseHTTPRequestHandler):
    timeout = 5

    def log_message(self, _format: str, *_args: object) -> None:
        return

    def _send(self, status: int, content_type: str, body: bytes, cache_control: str = "no-store") -> None:
        try:
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", cache_control)
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass

    def _send_json(self, status: int, payload: Any) -> None:
        body = json.dumps(payload, indent=2).encode("utf-8")
        self._send(status, "application/json; charset=utf-8", body, "no-store")

    def _read_json_body(self) -> dict[str, Any]:
        length_hdr = self.headers.get("Content-Length", "0")
        try:
            length = min(max(int(length_hdr), 0), 65536)
        except ValueError:
            return {}
        if length <= 0:
            return {}
        raw = self.rfile.read(length)
        if not raw:
            return {}
        try:
            parsed = json.loads(raw.decode("utf-8"))
            return parsed if isinstance(parsed, dict) else {}
        except (UnicodeDecodeError, json.JSONDecodeError):
            return {}

    def do_GET(self) -> None:
        path = self.path.split("?", 1)[0].rstrip("/") or "/"
        if path in {"/ping", "/health", "/heartbeat", "/status"}:
            self._send(200, "text/plain; charset=utf-8", HEALTH_PASS if _bot_alive.is_set() else HEALTH_FAIL)
        elif path == "/healthz":
            self._send(200, "text/plain; charset=utf-8", HEALTH_PASS if _bot_alive.is_set() else b"STANDBY")
        elif path in {"/json", "/api", "/api/status"}:
            self._send_json(200, _status_payload())
        else:
            asset = _resolve_static_asset(path)
            if asset is not None:
                body, ctype = asset
                cache_hdr = "public, max-age=31536000, immutable" if path.startswith("/assets/") else "no-store"
                self._send(200, ctype, body, cache_hdr)
            elif path != "/" and "." in Path(path).name:
                self._send(404, "text/plain; charset=utf-8", b"Not Found")
            else:
                self._send(200, "text/html; charset=utf-8", _status_page())

    def do_POST(self) -> None:
        path = self.path.split("?", 1)[0].rstrip("/") or "/"
        if path == "/api/bot/toggle":
            body = self._read_json_body()
            desired = body.get("enabled")
            if desired is not None and not isinstance(desired, bool):
                self._send_json(400, {"error": "'enabled' must be a boolean"})
                return
            payload = _invoke_control("toggle", desired)
            self._send_json(200, payload)
        elif path == "/api/bot/start":
            self._send_json(200, _invoke_control("start"))
        elif path == "/api/bot/stop":
            self._send_json(200, _invoke_control("stop"))
        elif path == "/api/bot/restart":
            self._send_json(200, _invoke_control("restart"))
        elif path == "/api/bot/logs/clear":
            clear_logs()
            append_log("Log konsol dibersihkan.", source="supervisor", level="info")
            self._send_json(200, _status_payload())
        elif path == "/api/bot/token":
            body = self._read_json_body()
            raw_token = body.get("token")
            if not isinstance(raw_token, str):
                self._send_json(400, {"error": "Field 'token' harus berupa teks."})
                return
            cleaned = raw_token.strip()
            if not cleaned:
                self._send_json(400, {"error": "DISCORD_TOKEN tidak boleh kosong."})
                return
            if any(ch.isspace() for ch in cleaned) or len(cleaned) > 512:
                self._send_json(400, {"error": "Format DISCORD_TOKEN tidak valid (tidak boleh mengandung spasi atau baris baru)."})
                return
            self._send_json(200, _invoke_control("set_token", cleaned))
        elif path == "/api/bot/token/clear":
            self._send_json(200, _invoke_control("set_token", ""))
        else:
            self._send_json(404, {"error": "Endpoint not found"})

    def do_HEAD(self) -> None:
        self._send(200, "text/plain; charset=utf-8", b"")

    def do_OPTIONS(self) -> None:
        try:
            self.send_response(204)
            self.send_header("Allow", "GET, POST, HEAD, OPTIONS")
            self.send_header("Content-Length", "0")
            self.end_headers()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass


class _HealthServer(http.server.ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


def _target_ports() -> list[int]:
    ports: list[int] = []
    for raw in (str(SERVER_PORT), os.environ.get("PORT", ""), os.environ.get("KEEP_ALIVE_EXTRA_PORT", "")):
        raw = raw.strip()
        if not raw:
            continue
        try:
            port = int(raw)
        except ValueError:
            continue
        if 1 <= port <= 65535 and port not in ports:
            ports.append(port)
    if 3000 not in ports:
        ports.insert(0, 3000)
    return ports


def _serve(port: int, required: bool) -> None:
    srv: http.server.ThreadingHTTPServer | None = None
    try:
        srv = _HealthServer(("0.0.0.0", port), _HealthHandler)
        with _state_lock:
            _servers.append(srv)
        log.info("Health server listening on :%s", port)
        srv.serve_forever(poll_interval=0.5)
    except OSError:
        if required:
            log.exception("Could not bind health server on :%s", port)
    finally:
        if srv is not None:
            with _state_lock:
                if srv in _servers:
                    _servers.remove(srv)
            srv.server_close()


def keep_alive() -> None:
    if any(t.is_alive() for t in _server_threads):
        return
    _stop_event.clear()
    _server_threads.clear()
    ports = _target_ports()
    for idx, port in enumerate(ports):
        thread = threading.Thread(
            target=_serve,
            args=(port, idx == 0),
            name=f"health-server-{port}",
            daemon=True,
        )
        _server_threads.append(thread)
        thread.start()
    log.info("Health monitoring enabled")


def set_bot_alive(alive: bool) -> None:
    if alive:
        _bot_alive.set()
    else:
        _bot_alive.clear()


def stop_all() -> None:
    _stop_event.set()
    with _state_lock:
        active_servers = list(_servers)
        active_threads = list(_server_threads)
    for srv in active_servers:
        try:
            srv.shutdown()
        except Exception:
            pass
    for thread in active_threads:
        if thread.is_alive():
            thread.join(timeout=3)
    with _state_lock:
        _servers.clear()
        _server_threads.clear()


if __name__ == "__main__":
    def _stop(_signal: int, _frame: object) -> None:
        stop_all()

    import signal
    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)
    keep_alive()
    _bot_alive.set()
    try:
        while not _stop_event.wait(1):
            pass
    finally:
        stop_all()
