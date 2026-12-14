from __future__ import annotations

import datetime as _dt
import fcntl
import importlib
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
import zipfile
from pathlib import Path
from typing import Callable


BASE_DIR = Path(__file__).resolve().parent
_RUNTIME_FALLBACK_DIR = Path(os.environ.get("KENV1_RUNTIME_DIR") or (Path(tempfile.gettempdir()) / "kenv1_runtime"))
_DEPS_ENV = os.environ.get("KENV1_DEPS_DIR", "").strip()
DEPS_DIR = Path(_DEPS_ENV) if _DEPS_ENV else (BASE_DIR / "deps" if os.access(BASE_DIR, os.W_OK) else _RUNTIME_FALLBACK_DIR / "deps")
if DEPS_DIR.exists() and str(DEPS_DIR) not in sys.path:
    sys.path.insert(0, str(DEPS_DIR))

BOT_FILE = BASE_DIR / "bot.py"
CONTROL_STATE_FILE = BASE_DIR / ".bot_control_state.json"
MIN_BACKOFF = 2
MAX_BACKOFF = 60

_INITIAL_EXTERNAL_ENV: dict[str, str] = {
    k: v for k, v in os.environ.items() if v != ""
}


def _read_dotenv_file() -> dict[str, str]:
    env_path = BASE_DIR / ".env"
    values: dict[str, str] = {}
    try:
        lines = env_path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return values
    for raw in lines:
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip()
        if not key:
            continue
        if len(value) >= 2 and value[0] == value[-1] and value[0] in {"'", '"'}:
            value = value[1:-1]
        values[key] = value
    return values


def write_discord_token_to_dotenv(token: str, env_path: Path | None = None) -> None:
    """Persist only DISCORD_TOKEN in .env without modifying other environment keys."""
    target = env_path or (BASE_DIR / ".env")
    cleaned = token.strip()
    if any(ch.isspace() for ch in cleaned) or len(cleaned) > 512:
        raise ValueError("Invalid DISCORD_TOKEN format")
    escaped = cleaned.replace("\\", "\\\\").replace('"', '\\"')
    new_line = f'DISCORD_TOKEN="{escaped}"'

    try:
        existing_lines = target.read_text(encoding="utf-8").splitlines()
    except OSError:
        existing_lines = []

    updated_lines: list[str] = []
    replaced = False
    for raw in existing_lines:
        stripped = raw.strip()
        if not replaced and stripped and not stripped.startswith("#") and "=" in stripped:
            key = stripped.split("=", 1)[0].strip()
            if key == "DISCORD_TOKEN":
                updated_lines.append(new_line)
                replaced = True
                continue
        updated_lines.append(raw)

    if not replaced:
        updated_lines.append(new_line)

    target.write_text("\n".join(updated_lines) + "\n", encoding="utf-8")


def resolve_token_metadata(
    dotenv_values: dict[str, str] | None = None,
    external_env: dict[str, str] | None = None,
) -> tuple[str, str]:
    """Return (effective_token, source) where source is 'dotenv', 'secrets', or 'none'."""
    dv = dotenv_values if dotenv_values is not None else _read_dotenv_file()
    ext = external_env if external_env is not None else _INITIAL_EXTERNAL_ENV
    dotenv_token = dv.get("DISCORD_TOKEN", "").strip()
    if dotenv_token:
        return dotenv_token, "dotenv"
    secret_token = ext.get("DISCORD_TOKEN", "").strip()
    if secret_token:
        return secret_token, "secrets"
    return "", "none"


def load_local_environment() -> dict[str, str]:
    """Build effective runtime environment; non-empty .env DISCORD_TOKEN overrides initial secrets."""
    merged = dict(_INITIAL_EXTERNAL_ENV)
    for k, v in os.environ.items():
        if k not in merged and v != "":
            merged[k] = v
    dotenv_values = _read_dotenv_file()
    for key, value in dotenv_values.items():
        if key == "DISCORD_TOKEN":
            continue
        if key not in _INITIAL_EXTERNAL_ENV:
            merged[key] = value
            os.environ[key] = value
    effective_token, _ = resolve_token_metadata(dotenv_values, _INITIAL_EXTERNAL_ENV)
    if effective_token:
        merged["DISCORD_TOKEN"] = effective_token
        os.environ["DISCORD_TOKEN"] = effective_token
    else:
        merged.pop("DISCORD_TOKEN", None)
        os.environ.pop("DISCORD_TOKEN", None)
    return merged


_SUPERVISOR_LOCK_HANDLE = None
_SUPERVISOR_MUTEX_SOCKET = None


def ensure_single_instance() -> None:
    """Ensure only one supervisor instance runs at any time."""
    global _SUPERVISOR_LOCK_HANDLE, _SUPERVISOR_MUTEX_SOCKET

    test_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        test_sock.settimeout(0.5)
        test_sock.connect(("127.0.0.1", 48290))
        test_sock.close()
        print("[supervisor] Active supervisor instance detected on port 48290. Exiting duplicate.", flush=True)
        sys.exit(0)
    except (ConnectionRefusedError, socket.timeout, OSError):
        try:
            test_sock.close()
        except Exception:
            pass

    _SUPERVISOR_MUTEX_SOCKET = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    _SUPERVISOR_MUTEX_SOCKET.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        _SUPERVISOR_MUTEX_SOCKET.bind(("127.0.0.1", 48290))
        _SUPERVISOR_MUTEX_SOCKET.listen(1)
    except OSError:
        print("[supervisor] Another supervisor instance is already active (port 48290 in use). Exiting duplicate.", flush=True)
        sys.exit(0)

    pid_file = Path(tempfile.gettempdir()) / "kenv1_supervisor.pid"
    pid_file.write_text(str(os.getpid()), encoding="utf-8")

    lock_file = Path(tempfile.gettempdir()) / "kenv1_supervisor.lock"
    try:
        _SUPERVISOR_LOCK_HANDLE = open(lock_file, "w")
        fcntl.flock(_SUPERVISOR_LOCK_HANDLE, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except (IOError, OSError):
        pass


def ensure_runtime_dependencies(log_fn: Callable[[str, str], None] | None = None) -> None:
    def emit(msg: str, level: str = "info") -> None:
        if log_fn is not None:
            log_fn(msg, level)
        else:
            print(msg, flush=True)

    lock_path = Path(tempfile.gettempdir()) / "kenv1_deps_bootstrap.lock"
    lock_file = None
    try:
        try:
            lock_file = open(lock_path, "w")
            fcntl.flock(lock_file, fcntl.LOCK_EX)
        except OSError:
            lock_file = None

        dist_index = BASE_DIR / "dist" / "index.html"
        if not dist_index.is_file() and shutil.which("npm"):
            emit("[supervisor] Membangun antarmuka web (vite build)...", "info")
            try:
                subprocess.run(["npm", "run", "build"], cwd=str(BASE_DIR), check=True)
                emit("[supervisor] Antarmuka web siap.", "info")
            except Exception as exc:
                emit(f"[supervisor] WARNING: Gagal build UI: {exc}", "warn")

        req_file = BASE_DIR / "requirements.txt"
        needs_pip = False
        try:
            discord_mod = importlib.import_module("discord")
            aiohttp_mod = importlib.import_module("aiohttp")
            lupa_mod = importlib.import_module("lupa")
            if not hasattr(discord_mod, "Intents") or not hasattr(aiohttp_mod, "ClientSession") or not hasattr(lupa_mod, "LuaRuntime"):
                needs_pip = True
        except Exception:
            needs_pip = True

        if needs_pip and req_file.is_file():
            emit(f"[supervisor] Memulihkan dependensi Python ke {DEPS_DIR}...", "info")
            try:
                shutil.rmtree(DEPS_DIR, ignore_errors=True)
                DEPS_DIR.mkdir(parents=True, exist_ok=True)
                env = os.environ.copy()
                pip_check = subprocess.run(
                    [sys.executable, "-m", "pip", "--version"],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
                if pip_check.returncode != 0:
                    pip_tool = Path(tempfile.gettempdir()) / "kenv1_pip_tool"
                    if not (pip_tool / "pip").is_dir():
                        get_pip = Path(tempfile.gettempdir()) / f"kenv1_get_pip_{os.getpid()}.py"
                        urllib.request.urlretrieve("https://bootstrap.pypa.io/get-pip.py", str(get_pip))
                        subprocess.run(
                            [sys.executable, str(get_pip), "--no-warn-script-location", "--target", str(pip_tool)],
                            check=True,
                        )
                        get_pip.unlink(missing_ok=True)
                    cur_pp = env.get("PYTHONPATH", "")
                    env["PYTHONPATH"] = f"{pip_tool}:{cur_pp}" if cur_pp else str(pip_tool)
                subprocess.run(
                    [
                        sys.executable, "-m", "pip", "install",
                        "--no-cache-dir", "--upgrade", "--target", str(DEPS_DIR),
                        "-r", str(req_file),
                    ],
                    env=env,
                    check=True,
                )
                if str(DEPS_DIR) not in sys.path:
                    sys.path.insert(0, str(DEPS_DIR))
                importlib.invalidate_caches()
                for mod_name in list(sys.modules):
                    if mod_name == "discord" or mod_name.startswith(("discord.", "aiohttp", "lupa")):
                        sys.modules.pop(mod_name, None)
                emit("[supervisor] Dependensi Python siap.", "info")
            except Exception as exc:
                emit(f"[supervisor] WARNING: Gagal memulihkan dependensi Python: {exc}", "warn")

        lune_env = os.environ.get("KENV1_LUNE_BIN", "").strip()
        if lune_env:
            lune_bin = Path(lune_env)
        elif os.access(BASE_DIR, os.W_OK):
            lune_bin = BASE_DIR / ".tools" / "lune-0.10.5" / "lune"
        else:
            lune_bin = _RUNTIME_FALLBACK_DIR / ".tools" / "lune-0.10.5" / "lune"
        if not (lune_bin.is_file() and os.access(lune_bin, os.X_OK)):
            emit("[supervisor] Memulihkan runtime Lune 0.10.5...", "info")
            try:
                import platform as _plat
                arch = _plat.machine().lower()
                lune_arch = "aarch64" if arch in {"aarch64", "arm64"} else "x86_64"
                lune_bin.parent.mkdir(parents=True, exist_ok=True)
                lune_zip = Path(tempfile.gettempdir()) / f"kenv1_lune_{lune_arch}_{os.getpid()}.zip"
                urllib.request.urlretrieve(
                    f"https://github.com/lune-org/lune/releases/download/v0.10.5/lune-0.10.5-linux-{lune_arch}.zip",
                    str(lune_zip),
                )
                with zipfile.ZipFile(lune_zip, "r") as zf:
                    zf.extractall(lune_bin.parent)
                lune_zip.unlink(missing_ok=True)
                os.chmod(lune_bin, 0o755)
                emit("[supervisor] Runtime Lune 0.10.5 siap.", "info")
            except Exception as exc:
                emit(f"[supervisor] WARNING: Gagal memulihkan Lune 0.10.5: {exc}", "warn")
    finally:
        if lock_file is not None:
            try:
                fcntl.flock(lock_file, fcntl.LOCK_UN)
            except OSError:
                pass
            try:
                lock_file.close()
            except OSError:
                pass


def _now_utc() -> str:
    return _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def load_control_state(state_path: Path | None) -> bool:
    if state_path is None or not state_path.is_file():
        return True
    try:
        raw = json.loads(state_path.read_text(encoding="utf-8"))
        if isinstance(raw, dict) and isinstance(raw.get("bot_enabled"), bool):
            return raw["bot_enabled"]
    except (OSError, json.JSONDecodeError):
        pass
    return True


def save_control_state(state_path: Path | None, bot_enabled: bool) -> None:
    if state_path is None:
        return
    try:
        payload = {"bot_enabled": bool(bot_enabled), "updated_at": _now_utc()}
        state_path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    except OSError:
        pass


class BotSupervisor:
    def __init__(self, keep_alive_mod: object, state_path: Path | None = None, manage_deps: bool = False) -> None:
        self._ka = keep_alive_mod
        self._state_path = state_path
        self._manage_deps = manage_deps
        self._deps_ready = not manage_deps
        self._lock = threading.Lock()
        self._wake = threading.Event()
        self._shutdown = threading.Event()
        self._desired_enabled = load_control_state(state_path)
        self._restart_requested = False
        self._restart_count = 0
        self._proc: subprocess.Popen[str] | None = None
        self._reader_thread: threading.Thread | None = None
        self._stopped_pids: set[int] = set()
        self._backoff = MIN_BACKOFF
        self._auth_error_seen = False
        self._auth_paused = False

    def _log(self, message: str, source: str = "supervisor", level: str = "info") -> None:
        print(message, flush=True)
        self._ka.append_log(message, source=source, level=level)

    def _save_state_locked(self) -> None:
        save_control_state(self._state_path, self._desired_enabled)

    def _terminate_child_locked(self) -> None:
        proc = self._proc
        if proc is None:
            return
        self._stopped_pids.add(proc.pid)
        if proc.poll() is None:
            try:
                proc.terminate()
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    pass
            except OSError:
                pass
        if proc.stdout is not None:
            try:
                proc.stdout.close()
            except OSError:
                pass
        self._proc = None
        self._ka.set_bot_alive(False)
        self._ka.update_bot_state(bot_pid=None, bot_started_at=None, bot_user=None)

    def _consume_child_line(self, line: str) -> None:
        clean = line.rstrip()
        if not clean:
            return
        print(clean, flush=True)
        lower = clean.lower()
        level = "info"
        if "warning:" in lower or "disconnected" in lower:
            level = "warn"
        elif "traceback" in lower or "error" in lower or "loginfailure" in lower or "improper token" in lower:
            level = "error"
        self._ka.append_log(clean, source="bot", level=level)

        if "[kenV1 | envlogger] Logged in as " in clean:
            user_str = clean.split("Logged in as ", 1)[1].strip()
            self._ka.update_bot_state(bot_user=user_str, last_error=None)
        elif "[kenV1 | envlogger] Ready." in clean or "[kenV1 | envlogger] Resumed Discord Gateway." in clean:
            self._ka.set_bot_alive(True)
            self._ka.update_bot_state(bot_state="online", last_error=None)
        elif "[kenV1 | envlogger] Disconnected from Discord Gateway." in clean:
            self._ka.set_bot_alive(False)
            with self._lock:
                if self._desired_enabled and not self._shutdown.is_set():
                    self._ka.update_bot_state(bot_state="starting")
        elif "[kenV1 | envlogger] WARNING: DISCORD_TOKEN is not set." in clean:
            self._ka.set_bot_alive(False)
            self._ka.update_bot_state(
                bot_state="standby",
                token_configured=False,
                last_error=None,
            )
        elif "loginfailure" in lower or "improper token has been passed" in lower or "401 unauthorized" in lower:
            with self._lock:
                self._auth_error_seen = True
            self._ka.set_bot_alive(False)
            self._ka.update_bot_state(
                bot_state="error",
                last_error="Token Discord tidak valid atau sudah dicabut (LoginFailure). Perbarui DISCORD_TOKEN melalui panel konfigurasi.",
            )
        elif "privilegedintentsrequired" in lower:
            with self._lock:
                self._auth_error_seen = True
            self._ka.set_bot_alive(False)
            self._ka.update_bot_state(
                bot_state="error",
                last_error="Bot memerlukan Message Content Intent aktif di Discord Developer Portal (PrivilegedIntentsRequired).",
            )

    def _spawn_child_locked(self) -> subprocess.Popen[str]:
        effective_env = load_local_environment()
        child_env = dict(effective_env)
        child_env["KENV1_SUPERVISOR_SUBPROCESS"] = "1"
        child_env["PYTHONUNBUFFERED"] = "1"
        eff_token, token_source = resolve_token_metadata()
        token_configured = bool(eff_token)

        proc = subprocess.Popen(
            [sys.executable, "-u", str(BOT_FILE)],
            cwd=str(BASE_DIR),
            env=child_env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            encoding="utf-8",
            errors="replace",
            bufsize=1,
        )
        self._proc = proc
        self._auth_error_seen = False
        self._auth_paused = False
        self._ka.set_bot_alive(False)
        self._ka.update_bot_state(
            bot_enabled=True,
            bot_state="starting",
            bot_pid=proc.pid,
            bot_started_at=time.time(),
            token_configured=token_configured,
            token_source=token_source,
            token_preview=self._ka.mask_token(eff_token),
            bot_user=None,
            last_error=None,
        )

        def _reader() -> None:
            assert proc.stdout is not None
            try:
                for line in proc.stdout:
                    self._consume_child_line(line)
            except Exception:
                pass
            finally:
                try:
                    proc.stdout.close()
                except Exception:
                    pass

        self._reader_thread = threading.Thread(target=_reader, name=f"bot-log-{proc.pid}", daemon=True)
        self._reader_thread.start()
        self._log(f"[supervisor] Proses bot dimulai (PID {proc.pid}).", source="supervisor", level="info")
        return proc

    def toggle(self, desired: bool | None = None) -> dict[str, object]:
        with self._lock:
            target = (not self._desired_enabled) if desired is None else bool(desired)
            if target:
                return self._start_locked(action_label="Nyalakan Bot")
            return self._stop_locked(action_label="Matikan Bot")

    def start(self) -> dict[str, object]:
        with self._lock:
            return self._start_locked(action_label="Nyalakan Bot")

    def stop(self) -> dict[str, object]:
        with self._lock:
            return self._stop_locked(action_label="Matikan Bot")

    def restart(self) -> dict[str, object]:
        with self._lock:
            self._desired_enabled = True
            self._save_state_locked()
            self._restart_requested = True
            self._auth_error_seen = False
            self._auth_paused = False
            self._restart_count += 1
            self._backoff = MIN_BACKOFF
            self._ka.set_bot_alive(False)
            self._ka.update_bot_state(
                bot_enabled=True,
                bot_state="restarting",
                restart_count=self._restart_count,
                last_error=None,
                last_action="Restart Bot",
                last_action_at=_now_utc(),
                bot_user=None,
            )
            self._log("[supervisor] Merestart proses bot atas permintaan web console...", source="supervisor", level="info")
            self._terminate_child_locked()
            self._wake.set()
        return self._ka._status_payload()

    def set_token(self, token: str) -> dict[str, object]:
        cleaned = str(token or "").strip()
        write_discord_token_to_dotenv(cleaned)
        load_local_environment()
        eff_token, token_source = resolve_token_metadata()
        with self._lock:
            self._backoff = MIN_BACKOFF
            self._auth_error_seen = False
            self._auth_paused = False
            action_label = "Simpan DISCORD_TOKEN" if cleaned else "Hapus DISCORD_TOKEN (.env)"
            self._ka.update_bot_state(
                token_configured=bool(eff_token),
                token_source=token_source,
                token_preview=self._ka.mask_token(eff_token),
                last_error=None,
                last_action=action_label,
                last_action_at=_now_utc(),
            )
            self._log(
                "[supervisor] DISCORD_TOKEN disimpan ke .env melalui web console."
                if cleaned
                else "[supervisor] DISCORD_TOKEN di .env dikosongkan melalui web console.",
                source="supervisor",
                level="info",
            )
            if self._desired_enabled:
                self._restart_requested = True
                self._restart_count += 1
                self._ka.set_bot_alive(False)
                self._ka.update_bot_state(
                    bot_state="restarting",
                    restart_count=self._restart_count,
                    bot_user=None,
                )
                self._terminate_child_locked()
                self._wake.set()
        return self._ka._status_payload()

    def _start_locked(self, action_label: str) -> dict[str, object]:
        already_running = self._proc is not None and self._proc.poll() is None
        self._desired_enabled = True
        self._save_state_locked()
        self._backoff = MIN_BACKOFF
        self._auth_error_seen = False
        self._auth_paused = False
        self._ka.update_bot_state(
            bot_enabled=True,
            last_action=action_label,
            last_action_at=_now_utc(),
            last_error=None,
        )
        if not already_running:
            self._ka.update_bot_state(bot_state="starting")
            self._log("[supervisor] Menyalakan proses bot...", source="supervisor", level="info")
            self._wake.set()
        return self._ka._status_payload()

    def _stop_locked(self, action_label: str) -> dict[str, object]:
        self._desired_enabled = False
        self._save_state_locked()
        self._restart_requested = False
        self._auth_error_seen = False
        self._auth_paused = False
        self._terminate_child_locked()
        self._ka.set_bot_alive(False)
        self._ka.update_bot_state(
            bot_enabled=False,
            bot_state="stopped",
            bot_pid=None,
            bot_started_at=None,
            bot_user=None,
            last_error=None,
            last_action=action_label,
            last_action_at=_now_utc(),
        )
        self._log("[supervisor] Bot dimatikan melalui web console.", source="supervisor", level="warn")
        self._wake.set()
        return self._ka._status_payload()

    def request_shutdown(self) -> None:
        self._shutdown.set()
        with self._lock:
            self._desired_enabled = False
            self._terminate_child_locked()
        self._wake.set()

    def run_forever(self) -> None:
        if self._manage_deps and not self._deps_ready:
            ensure_runtime_dependencies(
                log_fn=lambda msg, lvl: self._log(msg, source="supervisor", level=lvl)
            )
            self._deps_ready = True

        while not self._shutdown.is_set():
            with self._lock:
                enabled = self._desired_enabled
                paused = self._auth_paused
                proc = self._proc
                self._restart_requested = False

            if not enabled:
                self._ka.set_bot_alive(False)
                self._ka.update_bot_state(bot_enabled=False, bot_state="stopped", bot_pid=None, bot_started_at=None)
                self._wake.wait(timeout=1.0)
                self._wake.clear()
                continue

            if paused:
                self._wake.wait(timeout=1.0)
                self._wake.clear()
                continue

            if proc is None or proc.poll() is not None:
                with self._lock:
                    if not self._desired_enabled or self._auth_paused or self._shutdown.is_set():
                        continue
                    started_at = time.monotonic()
                    proc = self._spawn_child_locked()
            else:
                started_at = time.monotonic()

            # Wait while child is alive or until a control signal wakes us
            while not self._shutdown.is_set():
                code = proc.poll()
                if code is not None:
                    break
                with self._lock:
                    if not self._desired_enabled or self._restart_requested:
                        break
                self._wake.wait(timeout=0.4)
                self._wake.clear()

            if self._shutdown.is_set():
                break

            with self._lock:
                if proc.pid in self._stopped_pids:
                    self._stopped_pids.discard(proc.pid)
                    continue
                if self._restart_requested or not self._desired_enabled:
                    continue
                # Child exited unexpectedly while still enabled
                exit_code = proc.poll()
                if proc.stdout is not None:
                    try:
                        proc.stdout.close()
                    except OSError:
                        pass
                self._proc = None
                self._ka.set_bot_alive(False)
                self._ka.update_bot_state(bot_pid=None, bot_started_at=None, bot_user=None)
                if exit_code == 78 or self._auth_error_seen:
                    self._auth_paused = True
                    cur_status = self._ka._status_payload()
                    err_msg = cur_status.get("last_error") or (
                        "Token Discord tidak valid atau sudah dicabut (LoginFailure). Perbarui DISCORD_TOKEN melalui panel konfigurasi."
                    )
                    self._ka.update_bot_state(bot_state="error", last_error=err_msg)
                    self._log(
                        f"[supervisor] Bot berhenti karena kegagalan autentikasi/konfigurasi Discord (kode {exit_code}); menunggu pembaruan DISCORD_TOKEN.",
                        source="supervisor",
                        level="error",
                    )
                    continue
                if exit_code == 99:
                    self._log("[supervisor] Bot mendeteksi instance lain pada gateway (kode 99). Menunggu tindakan pengguna.", source="supervisor", level="error")
                    self._desired_enabled = False
                    self._save_state_locked()
                    self._ka.update_bot_state(
                        bot_enabled=False,
                        bot_state="error",
                        last_error="Instance bot lain sudah aktif pada port kunci gateway (kode 99).",
                    )
                    continue
                if exit_code == 0:
                    self._log("[supervisor] Proses bot berhenti dengan kode 0.", source="supervisor", level="info")
                    self._desired_enabled = False
                    self._save_state_locked()
                    self._ka.update_bot_state(bot_enabled=False, bot_state="stopped")
                    continue

                if time.monotonic() - started_at > 60:
                    self._backoff = MIN_BACKOFF
                else:
                    self._backoff = min(self._backoff * 2, MAX_BACKOFF)
                self._ka.update_bot_state(
                    bot_state="error",
                    last_error=f"Proses bot berhenti (exit code {exit_code}). Mencoba ulang dalam {self._backoff}s.",
                )
                self._log(
                    f"[supervisor] Bot berhenti dengan kode {exit_code}; mencoba ulang dalam {self._backoff}s.",
                    source="supervisor",
                    level="error",
                )
                wait_seconds = self._backoff

            # Interruptible backoff sleep
            deadline = time.monotonic() + wait_seconds
            while time.monotonic() < deadline and not self._shutdown.is_set():
                with self._lock:
                    if not self._desired_enabled or self._restart_requested:
                        break
                self._wake.wait(timeout=0.4)
                self._wake.clear()


def _parse_cli_port(argv: list[str]) -> str | None:
    for idx, arg in enumerate(argv):
        if arg == "--port" and idx + 1 < len(argv):
            val = argv[idx + 1].strip()
            if val.isdigit():
                return val
        elif arg.startswith("--port="):
            val = arg.split("=", 1)[1].strip()
            if val.isdigit():
                return val
    return None


def main() -> None:
    ensure_single_instance()
    load_local_environment()
    raw_port = os.environ.get("PORT", "").strip()
    cli_port = _parse_cli_port(sys.argv[1:])
    extra_port = cli_port or raw_port
    if extra_port and extra_port != "3000":
        os.environ["KEEP_ALIVE_EXTRA_PORT"] = extra_port
    if os.environ.get("PORT") == "8080":
        os.environ["PORT"] = "3000"
    else:
        os.environ.setdefault("PORT", "3000")

    import keep_alive

    initial_enabled = load_control_state(CONTROL_STATE_FILE)
    eff_token, token_source = resolve_token_metadata()
    keep_alive.update_bot_state(
        bot_enabled=initial_enabled,
        bot_state="starting" if initial_enabled else "stopped",
        token_configured=bool(eff_token),
        token_source=token_source,
        token_preview=keep_alive.mask_token(eff_token),
    )
    keep_alive.keep_alive()
    keep_alive.set_bot_alive(False)
    keep_alive.append_log("[supervisor] Web console aktif dan siap digunakan.", source="supervisor", level="info")

    supervisor = BotSupervisor(keep_alive, state_path=CONTROL_STATE_FILE, manage_deps=True)
    keep_alive.register_control_handlers(
        on_toggle=supervisor.toggle,
        on_start=supervisor.start,
        on_stop=supervisor.stop,
        on_restart=supervisor.restart,
        on_set_token=supervisor.set_token,
    )

    def _handle_signal(_signal: int, _frame: object) -> None:
        supervisor.request_shutdown()

    signal.signal(signal.SIGINT, _handle_signal)
    signal.signal(signal.SIGTERM, _handle_signal)

    try:
        supervisor.run_forever()
    finally:
        supervisor.request_shutdown()
        keep_alive.stop_all()


if __name__ == "__main__":
    main()
