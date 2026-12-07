import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { fileURLToPath } from 'node:url';
import { spawn, spawnSync, type ChildProcess } from 'node:child_process';
import type { Server } from 'node:http';
import express, { type Request, type Response } from 'express';

interface LogEntry {
  id: number;
  ts: string;
  source: string;
  level: string;
  message: string;
}

interface RuntimeState {
  bot_enabled: boolean;
  bot_alive: boolean;
  bot_state: string;
  bot_pid: number | null;
  bot_started_at: number | null;
  restart_count: number;
  token_configured: boolean;
  token_source: string;
  token_preview: string | null;
  bot_user: string | null;
  last_error: string | null;
  last_action: string | null;
  last_action_at: string | null;
}

const __filename = fileURLToPath(import.meta.url);
const BASE_DIR = path.dirname(__filename);
const DIST_DIR = path.resolve(BASE_DIR, 'dist');
const BOT_FILE = path.join(BASE_DIR, 'bot.py');
const LUNE_BIN = path.join(BASE_DIR, '.tools', 'lune-0.10.5', 'lune');
const DEPS_DIR = path.join(BASE_DIR, 'deps');
const CONTROL_STATE_FILE = path.join(BASE_DIR, '.bot_control_state.json');
const ENV_FILE = path.join(BASE_DIR, '.env');
const BANNER = 'kenV1 | envlogger';
const MIN_BACKOFF_MS = 2000;
const MAX_BACKOFF_MS = 60000;
const MAX_LOGS = 150;

const INITIAL_EXTERNAL_ENV: Record<string, string> = {};
for (const [k, v] of Object.entries(process.env)) {
  if (typeof v === 'string' && v !== '') {
    INITIAL_EXTERNAL_ENV[k] = v;
  }
}

const startTimeMs = Date.now();
let logSeq = 0;
const logs: LogEntry[] = [];

function nowUtc(): string {
  return new Date().toISOString().replace(/\.\d{3}Z$/, 'Z');
}

function maskToken(token: string): string | null {
  const cleaned = token.trim();
  if (!cleaned) return null;
  if (cleaned.length >= 8) {
    return `••••${cleaned.slice(-4)}`;
  }
  return '••••';
}

function readDotenvFile(): Record<string, string> {
  const values: Record<string, string> = {};
  let rawText = '';
  try {
    rawText = fs.readFileSync(ENV_FILE, 'utf8');
  } catch {
    return values;
  }
  for (const raw of rawText.split(/\r?\n/)) {
    const line = raw.trim();
    if (!line || line.startsWith('#') || !line.includes('=')) continue;
    const eqIdx = line.indexOf('=');
    const key = line.slice(0, eqIdx).trim();
    let value = line.slice(eqIdx + 1).trim();
    if (!key) continue;
    if (
      value.length >= 2 &&
      ((value.startsWith('"') && value.endsWith('"')) || (value.startsWith("'") && value.endsWith("'")))
    ) {
      value = value.slice(1, -1);
    }
    values[key] = value;
  }
  return values;
}

function writeDiscordTokenToDotenv(token: string): void {
  const cleaned = token.trim();
  if (cleaned.length > 512 || /\s/.test(cleaned)) {
    throw new Error('Invalid DISCORD_TOKEN format');
  }
  const escaped = cleaned.replace(/\\/g, '\\\\').replace(/"/g, '\\"');
  const newLine = `DISCORD_TOKEN="${escaped}"`;

  let existingLines: string[] = [];
  try {
    existingLines = fs.readFileSync(ENV_FILE, 'utf8').split(/\r?\n/);
    if (existingLines.length > 0 && existingLines[existingLines.length - 1] === '') {
      existingLines.pop();
    }
  } catch {
    existingLines = [];
  }

  const updatedLines: string[] = [];
  let replaced = false;
  for (const raw of existingLines) {
    const stripped = raw.trim();
    if (!replaced && stripped && !stripped.startsWith('#') && stripped.includes('=')) {
      const key = stripped.slice(0, stripped.indexOf('=')).trim();
      if (key === 'DISCORD_TOKEN') {
        updatedLines.push(newLine);
        replaced = true;
        continue;
      }
    }
    updatedLines.push(raw);
  }
  if (!replaced) {
    updatedLines.push(newLine);
  }
  fs.writeFileSync(ENV_FILE, `${updatedLines.join('\n')}\n`, 'utf8');
}

function resolveTokenMetadata(
  dotenvValues?: Record<string, string>,
  externalEnv?: Record<string, string>,
): { token: string; source: string } {
  const dv = dotenvValues ?? readDotenvFile();
  const ext = externalEnv ?? INITIAL_EXTERNAL_ENV;
  const dotenvToken = (dv.DISCORD_TOKEN ?? '').trim();
  if (dotenvToken) {
    return { token: dotenvToken, source: 'dotenv' };
  }
  const secretToken = (ext.DISCORD_TOKEN ?? '').trim();
  if (secretToken) {
    return { token: secretToken, source: 'secrets' };
  }
  return { token: '', source: 'none' };
}

function loadLocalEnvironment(): Record<string, string> {
  const merged: Record<string, string> = { ...INITIAL_EXTERNAL_ENV };
  for (const [k, v] of Object.entries(process.env)) {
    if (!(k in merged) && typeof v === 'string' && v !== '') {
      merged[k] = v;
    }
  }
  const dotenvValues = readDotenvFile();
  for (const [k, v] of Object.entries(dotenvValues)) {
    if (k === 'DISCORD_TOKEN') continue;
    if (!(k in INITIAL_EXTERNAL_ENV)) {
      merged[k] = v;
      process.env[k] = v;
    }
  }
  const { token } = resolveTokenMetadata(dotenvValues, INITIAL_EXTERNAL_ENV);
  if (token) {
    merged.DISCORD_TOKEN = token;
    process.env.DISCORD_TOKEN = token;
  } else {
    delete merged.DISCORD_TOKEN;
    delete process.env.DISCORD_TOKEN;
  }
  return merged;
}

function loadControlState(): boolean {
  try {
    if (!fs.existsSync(CONTROL_STATE_FILE)) return true;
    const raw = JSON.parse(fs.readFileSync(CONTROL_STATE_FILE, 'utf8')) as unknown;
    if (raw && typeof raw === 'object' && 'bot_enabled' in raw && typeof raw.bot_enabled === 'boolean') {
      return raw.bot_enabled;
    }
  } catch {
    // ignore malformed state file
  }
  return true;
}

function saveControlState(botEnabled: boolean): void {
  try {
    const payload = { bot_enabled: Boolean(botEnabled), updated_at: nowUtc() };
    fs.writeFileSync(CONTROL_STATE_FILE, `${JSON.stringify(payload, null, 2)}\n`, 'utf8');
  } catch {
    // ignore filesystem errors
  }
}

function detectPythonVersion(): { available: boolean; versionLabel: string } {
  try {
    const res = spawnSync('python3', ['--version'], {
      stdio: ['ignore', 'pipe', 'pipe'],
      encoding: 'utf8',
      timeout: 3000,
      shell: false,
    });
    if (res.status === 0) {
      const text = `${res.stdout ?? ''} ${res.stderr ?? ''}`.trim();
      const match = text.match(/Python\s+([^\s]+)/i);
      return { available: true, versionLabel: match ? match[1] : text || 'python3' };
    }
  } catch {
    // python3 not available
  }
  return { available: false, versionLabel: 'Node.js runtime (tanpa Python)' };
}

function luneReady(): boolean {
  try {
    fs.accessSync(LUNE_BIN, fs.constants.X_OK);
    return fs.statSync(LUNE_BIN).isFile();
  } catch {
    return false;
  }
}

function memoryMb(): number {
  return Math.max(0, Math.round(process.memoryUsage().rss / (1024 * 1024)));
}

function appendLog(message: string, source = 'supervisor', level = 'info'): void {
  const text = String(message).trimEnd();
  if (!text) return;
  logSeq += 1;
  logs.push({
    id: logSeq,
    ts: nowUtc(),
    source,
    level,
    message: text,
  });
  if (logs.length > MAX_LOGS) {
    logs.splice(0, logs.length - MAX_LOGS);
  }
}

function clearLogs(): void {
  logs.length = 0;
}

loadLocalEnvironment();
const pythonInfo = detectPythonVersion();
const hasBotFile = fs.existsSync(BOT_FILE);
const initialTokenMeta = resolveTokenMetadata();
let desiredEnabled = loadControlState();

const runtimeState: RuntimeState = {
  bot_enabled: desiredEnabled,
  bot_alive: false,
  bot_state: pythonInfo.available && hasBotFile ? (desiredEnabled ? 'starting' : 'stopped') : (desiredEnabled ? 'standby' : 'stopped'),
  bot_pid: null,
  bot_started_at: null,
  restart_count: 0,
  token_configured: Boolean(initialTokenMeta.token),
  token_source: initialTokenMeta.source,
  token_preview: maskToken(initialTokenMeta.token),
  bot_user: null,
  last_error: null,
  last_action: null,
  last_action_at: null,
};

let botProc: ChildProcess | null = null;
const stoppedPids = new Set<number>();
let backoffMs = MIN_BACKOFF_MS;
let respawnTimer: ReturnType<typeof setTimeout> | null = null;
let shuttingDown = false;
let authErrorSeen = false;
let botStartedMono = 0;
let depsReady = !pythonInfo.available || (fs.existsSync(DEPS_DIR) && luneReady());
let depsBootstrapping = false;

function clearRespawnTimer(): void {
  if (respawnTimer !== null) {
    clearTimeout(respawnTimer);
    respawnTimer = null;
  }
}

function buildStatusPayload() {
  const uptimeS = Math.max(0, Math.floor((Date.now() - startTimeMs) / 1000));
  const botUptimeS =
    runtimeState.bot_started_at !== null
      ? Math.max(0, Math.floor(Date.now() / 1000 - runtimeState.bot_started_at))
      : 0;
  let botState = runtimeState.bot_state || (runtimeState.bot_alive ? 'ok' : 'starting');
  if (runtimeState.bot_alive && (botState === 'starting' || botState === 'restarting')) {
    botState = 'online';
  }

  return {
    status: runtimeState.bot_alive ? 'ok' : botState,
    bot_enabled: runtimeState.bot_enabled,
    bot_alive: runtimeState.bot_alive,
    bot_state: botState,
    bot_pid: runtimeState.bot_pid,
    bot_uptime_s: botUptimeS,
    supervisor_pid: process.pid,
    uptime_s: uptimeS,
    pid: process.pid,
    restart_count: runtimeState.restart_count,
    token_configured: runtimeState.token_configured,
    token_source: runtimeState.token_source,
    token_preview: runtimeState.token_preview,
    bot_user: runtimeState.bot_user,
    last_error: runtimeState.last_error,
    last_action: runtimeState.last_action,
    last_action_at: runtimeState.last_action_at,
    hostname: os.hostname(),
    platform: `${os.type()} ${os.release()}`,
    python: pythonInfo.versionLabel,
    memory_mb: memoryMb(),
    lune_ready: luneReady(),
    server_time_utc: nowUtc(),
    logs: [...logs],
  };
}

function consumeChildLine(line: string): void {
  const clean = line.trimEnd();
  if (!clean) return;
  console.log(clean);
  const lower = clean.toLowerCase();
  let level = 'info';
  if (lower.includes('warning:') || lower.includes('disconnected')) {
    level = 'warn';
  } else if (
    lower.includes('traceback') ||
    lower.includes('error') ||
    lower.includes('loginfailure') ||
    lower.includes('improper token')
  ) {
    level = 'error';
  }
  appendLog(clean, 'bot', level);

  if (clean.includes('[kenV1 | envlogger] Logged in as ')) {
    const userStr = clean.split('Logged in as ', 2)[1]?.trim() ?? '';
    runtimeState.bot_user = userStr || null;
    runtimeState.last_error = null;
  } else if (
    clean.includes('[kenV1 | envlogger] Ready.') ||
    clean.includes('[kenV1 | envlogger] Resumed Discord Gateway.')
  ) {
    runtimeState.bot_alive = true;
    runtimeState.bot_state = 'online';
    runtimeState.last_error = null;
  } else if (clean.includes('[kenV1 | envlogger] Disconnected from Discord Gateway.')) {
    runtimeState.bot_alive = false;
    if (desiredEnabled && !shuttingDown) {
      runtimeState.bot_state = 'starting';
    }
  } else if (clean.includes('[kenV1 | envlogger] WARNING: DISCORD_TOKEN is not set.')) {
    runtimeState.bot_alive = false;
    runtimeState.bot_state = 'standby';
    runtimeState.token_configured = false;
    runtimeState.last_error = null;
  } else if (
    lower.includes('loginfailure') ||
    lower.includes('improper token has been passed') ||
    lower.includes('401 unauthorized')
  ) {
    authErrorSeen = true;
    runtimeState.bot_alive = false;
    runtimeState.bot_state = 'error';
    runtimeState.last_error =
      'Token Discord tidak valid atau sudah dicabut (LoginFailure). Perbarui DISCORD_TOKEN melalui panel konfigurasi.';
  } else if (lower.includes('privilegedintentsrequired')) {
    authErrorSeen = true;
    runtimeState.bot_alive = false;
    runtimeState.bot_state = 'error';
    runtimeState.last_error =
      'Bot memerlukan Message Content Intent aktif di Discord Developer Portal (PrivilegedIntentsRequired).';
  }
}

function terminateBotChild(): void {
  clearRespawnTimer();
  const proc = botProc;
  if (!proc) {
    runtimeState.bot_alive = false;
    runtimeState.bot_pid = null;
    runtimeState.bot_started_at = null;
    runtimeState.bot_user = null;
    return;
  }
  if (typeof proc.pid === 'number') {
    stoppedPids.add(proc.pid);
  }
  if (proc.exitCode === null && !proc.killed) {
    try {
      proc.kill('SIGTERM');
    } catch {
      // ignore
    }
    const pid = proc.pid;
    setTimeout(() => {
      if (proc.exitCode === null && pid) {
        try {
          proc.kill('SIGKILL');
        } catch {
          // ignore
        }
      }
    }, 4000).unref();
  }
  botProc = null;
  runtimeState.bot_alive = false;
  runtimeState.bot_pid = null;
  runtimeState.bot_started_at = null;
  runtimeState.bot_user = null;
}

function ensurePythonDepsThenStart(): void {
  if (!pythonInfo.available || !hasBotFile || shuttingDown || !desiredEnabled) {
    return;
  }
  if (depsReady) {
    spawnBotChild();
    return;
  }
  if (depsBootstrapping) return;
  depsBootstrapping = true;
  appendLog('[supervisor] Memeriksa dan memulihkan dependensi Python / Lune...', 'supervisor', 'info');

  const prep = spawn('python3', ['-u', '-c', 'import main; main.ensure_runtime_dependencies()'], {
    cwd: BASE_DIR,
    env: { ...loadLocalEnvironment(), PYTHONUNBUFFERED: '1' },
    stdio: ['ignore', 'pipe', 'pipe'],
    shell: false,
  });

  const handleChunk = (buf: Buffer) => {
    for (const ln of buf.toString('utf8').split(/\r?\n/)) {
      const trimmed = ln.trim();
      if (trimmed) {
        console.log(trimmed);
        appendLog(trimmed, 'supervisor', trimmed.toLowerCase().includes('warning') ? 'warn' : 'info');
      }
    }
  };
  prep.stdout?.on('data', handleChunk);
  prep.stderr?.on('data', handleChunk);

  prep.on('close', () => {
    depsBootstrapping = false;
    depsReady = true;
    if (desiredEnabled && !shuttingDown && !botProc) {
      spawnBotChild();
    }
  });
  prep.on('error', (err) => {
    depsBootstrapping = false;
    depsReady = true;
    appendLog(`[supervisor] Peringatan persiapan dependensi: ${err.message}`, 'supervisor', 'warn');
    if (desiredEnabled && !shuttingDown && !botProc) {
      spawnBotChild();
    }
  });
}

function spawnBotChild(): void {
  if (!pythonInfo.available || !hasBotFile || shuttingDown || !desiredEnabled) {
    return;
  }
  if (botProc && botProc.exitCode === null) {
    return;
  }
  if (!depsReady) {
    ensurePythonDepsThenStart();
    return;
  }

  const effectiveEnv = loadLocalEnvironment();
  const childEnv: Record<string, string> = {
    ...effectiveEnv,
    KENV1_SUPERVISOR_SUBPROCESS: '1',
    PYTHONUNBUFFERED: '1',
  };
  const tokenMeta = resolveTokenMetadata();

  const proc = spawn('python3', ['-u', BOT_FILE], {
    cwd: BASE_DIR,
    env: childEnv,
    stdio: ['ignore', 'pipe', 'pipe'],
    shell: false,
  });

  botProc = proc;
  botStartedMono = Date.now();
  authErrorSeen = false;
  runtimeState.bot_enabled = true;
  runtimeState.bot_alive = false;
  runtimeState.bot_state = 'starting';
  runtimeState.bot_pid = proc.pid ?? null;
  runtimeState.bot_started_at = Math.floor(Date.now() / 1000);
  runtimeState.token_configured = Boolean(tokenMeta.token);
  runtimeState.token_source = tokenMeta.source;
  runtimeState.token_preview = maskToken(tokenMeta.token);
  runtimeState.bot_user = null;
  runtimeState.last_error = null;

  if (proc.pid) {
    const msg = `[supervisor] Proses bot dimulai (PID ${proc.pid}).`;
    console.log(msg);
    appendLog(msg, 'supervisor', 'info');
  }

  let stdoutBuf = '';
  let stderrBuf = '';
  const flushStream = (chunk: Buffer, isErr: boolean) => {
    const text = chunk.toString('utf8');
    if (isErr) {
      stderrBuf += text;
      const lines = stderrBuf.split(/\r?\n/);
      stderrBuf = lines.pop() ?? '';
      for (const ln of lines) consumeChildLine(ln);
    } else {
      stdoutBuf += text;
      const lines = stdoutBuf.split(/\r?\n/);
      stdoutBuf = lines.pop() ?? '';
      for (const ln of lines) consumeChildLine(ln);
    }
  };

  proc.stdout?.on('data', (d: Buffer) => flushStream(d, false));
  proc.stderr?.on('data', (d: Buffer) => flushStream(d, true));

  proc.on('close', (code) => {
    if (stdoutBuf.trim()) consumeChildLine(stdoutBuf);
    if (stderrBuf.trim()) consumeChildLine(stderrBuf);

    const pid = proc.pid;
    if (pid !== undefined && stoppedPids.has(pid)) {
      stoppedPids.delete(pid);
      return;
    }
    if (botProc === proc) {
      botProc = null;
    }
    runtimeState.bot_alive = false;
    runtimeState.bot_pid = null;
    runtimeState.bot_started_at = null;
    runtimeState.bot_user = null;

    if (shuttingDown || !desiredEnabled) {
      return;
    }

    if (code === 99) {
      appendLog(
        '[supervisor] Bot mendeteksi instance lain pada gateway (kode 99). Menunggu tindakan pengguna.',
        'supervisor',
        'error',
      );
      desiredEnabled = false;
      saveControlState(false);
      runtimeState.bot_enabled = false;
      runtimeState.bot_state = 'error';
      runtimeState.last_error = 'Instance bot lain sudah aktif pada port kunci gateway (kode 99).';
      return;
    }

    if (code === 0) {
      appendLog('[supervisor] Proses bot berhenti dengan kode 0.', 'supervisor', 'info');
      desiredEnabled = false;
      saveControlState(false);
      runtimeState.bot_enabled = false;
      runtimeState.bot_state = 'stopped';
      return;
    }

    if (code === 78 || authErrorSeen) {
      runtimeState.bot_alive = false;
      runtimeState.bot_state = 'error';
      if (!runtimeState.last_error) {
        runtimeState.last_error =
          'Token Discord tidak valid atau sudah dicabut (LoginFailure). Perbarui DISCORD_TOKEN melalui panel konfigurasi.';
      }
      appendLog(
        `[supervisor] Bot berhenti karena kegagalan autentikasi/konfigurasi Discord (kode ${code ?? 78}); menunggu pembaruan DISCORD_TOKEN.`,
        'supervisor',
        'error',
      );
      return;
    }

    if (Date.now() - botStartedMono > 60000) {
      backoffMs = MIN_BACKOFF_MS;
    } else {
      backoffMs = Math.min(backoffMs * 2, MAX_BACKOFF_MS);
    }

    const waitSec = Math.round(backoffMs / 1000);
    runtimeState.bot_state = 'error';
    runtimeState.last_error = `Proses bot berhenti (exit code ${code ?? 'unknown'}). Mencoba ulang dalam ${waitSec}s.`;
    appendLog(
      `[supervisor] Bot berhenti dengan kode ${code ?? 'unknown'}; mencoba ulang dalam ${waitSec}s.`,
      'supervisor',
      'error',
    );

    clearRespawnTimer();
    respawnTimer = setTimeout(() => {
      respawnTimer = null;
      if (desiredEnabled && !shuttingDown) {
        spawnBotChild();
      }
    }, backoffMs);
  });

  proc.on('error', (err) => {
    runtimeState.bot_alive = false;
    runtimeState.bot_pid = null;
    runtimeState.bot_started_at = null;
    runtimeState.bot_state = 'error';
    runtimeState.last_error = `Gagal menjalankan proses bot: ${err.message}`;
    appendLog(`[supervisor] Gagal menjalankan bot: ${err.message}`, 'supervisor', 'error');
  });
}

function controlStart(actionLabel = 'Nyalakan Bot') {
  desiredEnabled = true;
  saveControlState(true);
  backoffMs = MIN_BACKOFF_MS;
  authErrorSeen = false;
  runtimeState.bot_enabled = true;
  runtimeState.last_action = actionLabel;
  runtimeState.last_action_at = nowUtc();
  runtimeState.last_error = null;

  if (pythonInfo.available && hasBotFile) {
    if (!botProc || botProc.exitCode !== null) {
      runtimeState.bot_state = 'starting';
      appendLog('[supervisor] Menyalakan proses bot...', 'supervisor', 'info');
      ensurePythonDepsThenStart();
    }
  } else {
    runtimeState.bot_state = 'standby';
    appendLog('Bot dinyalakan (mode standby Node.js).', 'supervisor', 'info');
  }
  return buildStatusPayload();
}

function controlStop(actionLabel = 'Matikan Bot') {
  desiredEnabled = false;
  saveControlState(false);
  authErrorSeen = false;
  terminateBotChild();
  runtimeState.bot_enabled = false;
  runtimeState.bot_alive = false;
  runtimeState.bot_state = 'stopped';
  runtimeState.bot_pid = null;
  runtimeState.bot_started_at = null;
  runtimeState.bot_user = null;
  runtimeState.last_error = null;
  runtimeState.last_action = actionLabel;
  runtimeState.last_action_at = nowUtc();
  appendLog('[supervisor] Bot dimatikan melalui web console.', 'supervisor', 'warn');
  return buildStatusPayload();
}

function controlToggle(desired?: boolean) {
  const target = desired === undefined ? !desiredEnabled : Boolean(desired);
  return target ? controlStart('Nyalakan Bot') : controlStop('Matikan Bot');
}

function controlRestart() {
  desiredEnabled = true;
  saveControlState(true);
  backoffMs = MIN_BACKOFF_MS;
  authErrorSeen = false;
  runtimeState.bot_enabled = true;
  runtimeState.bot_alive = false;
  runtimeState.bot_state = pythonInfo.available && hasBotFile ? 'restarting' : 'standby';
  runtimeState.restart_count += 1;
  runtimeState.last_error = null;
  runtimeState.last_action = 'Restart Bot';
  runtimeState.last_action_at = nowUtc();
  runtimeState.bot_user = null;

  if (pythonInfo.available && hasBotFile) {
    appendLog('[supervisor] Merestart proses bot atas permintaan web console...', 'supervisor', 'info');
    terminateBotChild();
    ensurePythonDepsThenStart();
  } else {
    appendLog('[supervisor] Restart konsol web (mode Node.js standby).', 'supervisor', 'info');
  }
  return buildStatusPayload();
}

function controlSetToken(token: string) {
  const cleaned = token.trim();
  writeDiscordTokenToDotenv(cleaned);
  loadLocalEnvironment();
  const meta = resolveTokenMetadata();

  backoffMs = MIN_BACKOFF_MS;
  authErrorSeen = false;
  runtimeState.token_configured = Boolean(meta.token);
  runtimeState.token_source = meta.source;
  runtimeState.token_preview = maskToken(meta.token);
  runtimeState.last_error = null;
  runtimeState.last_action = cleaned ? 'Simpan DISCORD_TOKEN' : 'Hapus DISCORD_TOKEN (.env)';
  runtimeState.last_action_at = nowUtc();

  appendLog(
    cleaned
      ? '[supervisor] DISCORD_TOKEN disimpan ke .env melalui web console.'
      : '[supervisor] DISCORD_TOKEN di .env dikosongkan melalui web console.',
    'supervisor',
    'info',
  );

  if (desiredEnabled && pythonInfo.available && hasBotFile) {
    runtimeState.restart_count += 1;
    runtimeState.bot_alive = false;
    runtimeState.bot_state = 'restarting';
    runtimeState.bot_user = null;
    terminateBotChild();
    ensurePythonDepsThenStart();
  }
  return buildStatusPayload();
}

function escapeHtml(text: string): string {
  return text
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

function renderFallbackHtml(): string {
  const payload = buildStatusPayload();
  const rows = Object.entries(payload)
    .filter(([k]) => k !== 'logs')
    .map(
      ([k, v]) =>
        `<tr><th>${escapeHtml(k)}</th><td class="${k === 'status' ? escapeHtml(String(v)) : ''}">${escapeHtml(String(v))}</td></tr>`,
    )
    .join('');
  return `<!doctype html><html><head><meta charset="utf-8"><title>${escapeHtml(BANNER)}</title><style>body{background:#0d0d0d;color:#e0e0e0;font-family:system-ui,sans-serif;padding:2rem}h1{color:#ff9900}.ok{color:#44ff88}.starting,.standby{color:#ffcc00}table{border-collapse:collapse;max-width:720px;width:100%}td,th{border:1px solid #333;padding:.5rem;text-align:left}th{color:#ff9900;background:#1a1a1a}</style></head><body><h1>${escapeHtml(BANNER)}</h1><table>${rows}</table></body></html>`;
}

function resolveDistAsset(reqPath: string): { filePath: string; isAsset: boolean } | null {
  if (!fs.existsSync(DIST_DIR) || !fs.statSync(DIST_DIR).isDirectory()) {
    return null;
  }
  const cleanRel = reqPath.replace(/^\/+/, '');
  if (cleanRel) {
    const resolved = path.resolve(DIST_DIR, cleanRel);
    if (resolved !== DIST_DIR && !resolved.startsWith(`${DIST_DIR}${path.sep}`)) {
      return null;
    }
    try {
      if (fs.existsSync(resolved) && fs.statSync(resolved).isFile()) {
        return { filePath: resolved, isAsset: reqPath.startsWith('/assets/') };
      }
    } catch {
      return null;
    }
    if (path.basename(cleanRel).includes('.')) {
      return null;
    }
  }
  const indexHtml = path.join(DIST_DIR, 'index.html');
  if (fs.existsSync(indexHtml) && fs.statSync(indexHtml).isFile()) {
    return { filePath: indexHtml, isAsset: false };
  }
  return null;
}

const app = express();
app.disable('x-powered-by');
app.use(express.json({ limit: '64kb' }));

app.get(['/ping', '/health', '/heartbeat', '/status'], (_req: Request, res: Response) => {
  res.setHeader('Cache-Control', 'no-store');
  res.status(200).type('text/plain; charset=utf-8').send(runtimeState.bot_alive ? 'OK' : 'FAIL');
});

app.get('/healthz', (_req: Request, res: Response) => {
  res.setHeader('Cache-Control', 'no-store');
  res.status(200).type('text/plain; charset=utf-8').send(runtimeState.bot_alive ? 'OK' : 'STANDBY');
});

app.get(['/json', '/api', '/api/status'], (_req: Request, res: Response) => {
  res.setHeader('Cache-Control', 'no-store');
  res.status(200).json(buildStatusPayload());
});

app.post('/api/bot/toggle', (req: Request, res: Response) => {
  const body = (req.body && typeof req.body === 'object' ? req.body : {}) as Record<string, unknown>;
  const desired = body.enabled;
  if (desired !== undefined && typeof desired !== 'boolean') {
    res.status(400).json({ error: "'enabled' must be a boolean" });
    return;
  }
  res.setHeader('Cache-Control', 'no-store');
  res.status(200).json(controlToggle(desired));
});

app.post('/api/bot/start', (_req: Request, res: Response) => {
  res.setHeader('Cache-Control', 'no-store');
  res.status(200).json(controlStart('Nyalakan Bot'));
});

app.post('/api/bot/stop', (_req: Request, res: Response) => {
  res.setHeader('Cache-Control', 'no-store');
  res.status(200).json(controlStop('Matikan Bot'));
});

app.post('/api/bot/restart', (_req: Request, res: Response) => {
  res.setHeader('Cache-Control', 'no-store');
  res.status(200).json(controlRestart());
});

app.post('/api/bot/logs/clear', (_req: Request, res: Response) => {
  clearLogs();
  appendLog('Log konsol dibersihkan.', 'supervisor', 'info');
  res.setHeader('Cache-Control', 'no-store');
  res.status(200).json(buildStatusPayload());
});

app.post('/api/bot/token', (req: Request, res: Response) => {
  const body = (req.body && typeof req.body === 'object' ? req.body : {}) as Record<string, unknown>;
  const rawToken = body.token;
  if (typeof rawToken !== 'string') {
    res.status(400).json({ error: "Field 'token' harus berupa teks." });
    return;
  }
  const cleaned = rawToken.trim();
  if (!cleaned) {
    res.status(400).json({ error: 'DISCORD_TOKEN tidak boleh kosong.' });
    return;
  }
  if (/\s/.test(cleaned) || cleaned.length > 512) {
    res.status(400).json({
      error: 'Format DISCORD_TOKEN tidak valid (tidak boleh mengandung spasi atau baris baru).',
    });
    return;
  }
  res.setHeader('Cache-Control', 'no-store');
  res.status(200).json(controlSetToken(cleaned));
});

app.post('/api/bot/token/clear', (_req: Request, res: Response) => {
  res.setHeader('Cache-Control', 'no-store');
  res.status(200).json(controlSetToken(''));
});

app.use((req: Request, res: Response) => {
  if (req.method === 'HEAD') {
    res.status(200).type('text/plain; charset=utf-8').end();
    return;
  }
  if (req.method === 'OPTIONS') {
    res.setHeader('Allow', 'GET, POST, HEAD, OPTIONS');
    res.status(204).end();
    return;
  }
  if (req.method === 'POST') {
    res.status(404).json({ error: 'Endpoint not found' });
    return;
  }

  const asset = resolveDistAsset(req.path);
  if (asset) {
    res.setHeader(
      'Cache-Control',
      asset.isAsset ? 'public, max-age=31536000, immutable' : 'no-store',
    );
    res.sendFile(asset.filePath);
    return;
  }
  if (req.path !== '/' && path.basename(req.path).includes('.')) {
    res.status(404).type('text/plain; charset=utf-8').send('Not Found');
    return;
  }
  res.setHeader('Cache-Control', 'no-store');
  res.status(200).type('text/html; charset=utf-8').send(renderFallbackHtml());
});

function parseCliPort(argv: string[]): number | null {
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--port' && i + 1 < argv.length) {
      const n = Number.parseInt(argv[i + 1].trim(), 10);
      if (Number.isInteger(n) && n >= 1 && n <= 65535) return n;
    } else if (arg.startsWith('--port=')) {
      const n = Number.parseInt(arg.slice(7).trim(), 10);
      if (Number.isInteger(n) && n >= 1 && n <= 65535) return n;
    }
  }
  return null;
}

function targetPorts(): number[] {
  const ports: number[] = [];
  const candidates = [
    parseCliPort(process.argv.slice(2)),
    Number.parseInt((process.env.PORT ?? '').trim(), 10),
    3000,
  ];
  for (const port of candidates) {
    if (typeof port === 'number' && Number.isInteger(port) && port >= 1 && port <= 65535 && !ports.includes(port)) {
      ports.push(port);
    }
  }
  return ports.length > 0 ? ports : [3000];
}

const activeServers: Server[] = [];

function startServers(): void {
  const ports = targetPorts();
  ports.forEach((port, idx) => {
    const srv = app.listen(port, '0.0.0.0', () => {
      console.log(`[Server] Listening on http://0.0.0.0:${port}`);
    });
    srv.on('error', (err: NodeJS.ErrnoException) => {
      if (idx === 0) {
        console.error(`[Server] Failed to bind primary port :${port}:`, err.message);
        process.exit(1);
      }
    });
    activeServers.push(srv);
  });
}

function shutdown(): void {
  if (shuttingDown) return;
  shuttingDown = true;
  terminateBotChild();
  for (const srv of activeServers) {
    try {
      srv.close();
    } catch {
      // ignore
    }
  }
  setTimeout(() => process.exit(0), 250).unref();
}

process.on('SIGINT', shutdown);
process.on('SIGTERM', shutdown);

appendLog('[supervisor] Web console aktif dan siap digunakan.', 'supervisor', 'info');
startServers();

if (pythonInfo.available && hasBotFile) {
  if (desiredEnabled) {
    ensurePythonDepsThenStart();
  }
} else {
  appendLog(
    '[supervisor] Runtime Python tidak ditemukan di kontainer Node.js; konsol web berjalan dalam mode standby.',
    'supervisor',
    'warn',
  );
}
