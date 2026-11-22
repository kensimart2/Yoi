export type BotLifecycleState =
  | 'online'
  | 'starting'
  | 'restarting'
  | 'standby'
  | 'stopped'
  | 'error';

export type LogLevel = 'info' | 'warn' | 'error';
export type LogSource = 'bot' | 'supervisor';
export type LogFilter = 'all' | 'bot' | 'supervisor' | 'error';
export type TokenSource = 'dotenv' | 'secrets' | 'none';

export interface LogEntry {
  id: number;
  ts: string;
  source: LogSource | string;
  level: LogLevel | string;
  message: string;
}

export interface BotStatusResponse {
  status: string;
  bot_enabled: boolean;
  bot_alive: boolean;
  bot_state: BotLifecycleState | string;
  bot_pid: number | null;
  bot_uptime_s: number;
  supervisor_pid: number;
  uptime_s: number;
  pid: number;
  restart_count: number;
  token_configured: boolean;
  token_source?: TokenSource | string;
  token_preview?: string | null;
  bot_user: string | null;
  last_error: string | null;
  last_action: string | null;
  last_action_at: string | null;
  hostname: string;
  platform: string;
  python: string;
  memory_mb: number;
  lune_ready: boolean;
  server_time_utc: string;
  logs: LogEntry[];
}

export interface BotStateDescriptor {
  state: BotLifecycleState;
  label: string;
  description: string;
  tone: 'success' | 'warning' | 'danger' | 'neutral';
}

export function formatDuration(totalSeconds: number): string {
  const safe = Math.max(0, Math.floor(Number.isFinite(totalSeconds) ? totalSeconds : 0));
  const days = Math.floor(safe / 86400);
  const hours = Math.floor((safe % 86400) / 3600);
  const minutes = Math.floor((safe % 3600) / 60);
  const seconds = safe % 60;

  if (days > 0) {
    return `${days}h ${String(hours).padStart(2, '0')}j ${String(minutes).padStart(2, '0')}m`;
  }
  if (hours > 0) {
    return `${hours}j ${String(minutes).padStart(2, '0')}m ${String(seconds).padStart(2, '0')}s`;
  }
  if (minutes > 0) {
    return `${minutes}m ${String(seconds).padStart(2, '0')}s`;
  }
  return `${seconds}s`;
}

export function validateDiscordTokenInput(raw: string): { valid: boolean; cleaned: string; error: string | null } {
  const cleaned = raw.trim();
  if (!cleaned) {
    return {
      valid: false,
      cleaned: '',
      error: 'DISCORD_TOKEN tidak boleh kosong.',
    };
  }
  if (/\s/.test(cleaned)) {
    return {
      valid: false,
      cleaned,
      error: 'DISCORD_TOKEN tidak boleh mengandung spasi atau baris baru.',
    };
  }
  if (cleaned.length > 512) {
    return {
      valid: false,
      cleaned,
      error: 'Panjang DISCORD_TOKEN melebihi batas wajar.',
    };
  }
  return { valid: true, cleaned, error: null };
}

export function formatTokenSourceLabel(
  configured: boolean,
  source?: TokenSource | string,
  preview?: string | null,
): string {
  if (!configured) {
    return 'Belum diatur';
  }
  const suffix = preview ? ` (${preview})` : '';
  if (source === 'dotenv') {
    return `Tersimpan di .env${suffix}`;
  }
  if (source === 'secrets') {
    return `Aktif dari Secrets${suffix}`;
  }
  return `Tersedia${suffix}`;
}

export function getBotStateDescriptor(data: BotStatusResponse): BotStateDescriptor {
  if (!data.bot_enabled || data.bot_state === 'stopped') {
    return {
      state: 'stopped',
      label: 'Mati (Nonaktif)',
      description: 'Proses bot dimatikan oleh kontrol web. Nyalakan toggle untuk menjalankan bot kembali.',
      tone: 'neutral',
    };
  }

  if (data.bot_state === 'error' || Boolean(data.last_error)) {
    return {
      state: 'error',
      label: 'Error',
      description: data.last_error || 'Proses bot mengalami kegagalan dan memerlukan pemeriksaan atau restart.',
      tone: 'danger',
    };
  }

  if (data.bot_alive || data.bot_state === 'online' || data.status === 'ok') {
    return {
      state: 'online',
      label: 'Aktif · Terhubung',
      description: data.bot_user
        ? `Terhubung ke Discord Gateway sebagai ${data.bot_user}.`
        : 'Bot terhubung ke Discord Gateway dan siap memproses perintah.',
      tone: 'success',
    };
  }

  if (data.bot_state === 'standby' || !data.token_configured) {
    return {
      state: 'standby',
      label: 'Standby · Token Kosong',
      description: 'Proses dalam mode siaga. Masukkan DISCORD_TOKEN di bawah lalu tekan Enter.',
      tone: 'warning',
    };
  }

  if (data.bot_state === 'restarting') {
    return {
      state: 'restarting',
      label: 'Merestart...',
      description: 'Menghentikan sesi lama dan memulai proses bot baru.',
      tone: 'warning',
    };
  }

  return {
    state: 'starting',
    label: 'Menghubungkan...',
    description: 'Proses bot aktif dan sedang membuka koneksi ke Discord Gateway.',
    tone: 'warning',
  };
}

export function filterLogs(
  logs: LogEntry[],
  filter: LogFilter,
  searchQuery: string,
): LogEntry[] {
  const normalizedQuery = searchQuery.trim().toLowerCase();
  return logs.filter((entry) => {
    if (filter === 'bot' && entry.source !== 'bot') {
      return false;
    }
    if (filter === 'supervisor' && entry.source !== 'supervisor') {
      return false;
    }
    if (filter === 'error' && entry.level !== 'error' && entry.level !== 'warn') {
      return false;
    }
    if (normalizedQuery) {
      const hay = `${entry.message} ${entry.source} ${entry.level}`.toLowerCase();
      if (!hay.includes(normalizedQuery)) {
        return false;
      }
    }
    return true;
  });
}

export function formatUtcTimestamp(iso: string | null | undefined): string {
  if (!iso) return '—';
  const match = iso.match(/T(\d{2}:\d{2}:\d{2})Z/);
  if (match) {
    return `${match[1]} UTC`;
  }
  return iso;
}

export function canTriggerBotAction(pendingAction: string | null): boolean {
  return pendingAction === null;
}
