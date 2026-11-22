import test from 'node:test';
import assert from 'node:assert/strict';
import {
  canTriggerBotAction,
  filterLogs,
  formatDuration,
  formatTokenSourceLabel,
  formatUtcTimestamp,
  getBotStateDescriptor,
  validateDiscordTokenInput,
  type BotStatusResponse,
  type LogEntry,
} from './botStatus';

const baseStatus: BotStatusResponse = {
  status: 'starting',
  bot_enabled: true,
  bot_alive: false,
  bot_state: 'starting',
  bot_pid: 412,
  bot_uptime_s: 35,
  supervisor_pid: 200,
  uptime_s: 90,
  pid: 200,
  restart_count: 0,
  token_configured: true,
  token_source: 'secrets',
  token_preview: '••••1234',
  bot_user: null,
  last_error: null,
  last_action: null,
  last_action_at: null,
  hostname: 'localhost',
  platform: 'Linux 4.19',
  python: '3.11.2',
  memory_mb: 64,
  lune_ready: true,
  server_time_utc: '2026-11-22T06:10:00Z',
  logs: [],
};

test('formatDuration formats seconds, minutes, hours, and days accurately', () => {
  assert.equal(formatDuration(0), '0s');
  assert.equal(formatDuration(45), '45s');
  assert.equal(formatDuration(65), '1m 05s');
  assert.equal(formatDuration(3665), '1j 01m 05s');
  assert.equal(formatDuration(90000), '1h 01j 00m');
});

test('validateDiscordTokenInput rejects empty or whitespace-containing tokens and trims valid tokens', () => {
  assert.equal(validateDiscordTokenInput('   ').valid, false);
  assert.equal(validateDiscordTokenInput('abc def').valid, false);
  const ok = validateDiscordTokenInput('  MTIzNDU2Nzg5.abcdef.ghijkl  ');
  assert.equal(ok.valid, true);
  assert.equal(ok.cleaned, 'MTIzNDU2Nzg5.abcdef.ghijkl');
});

test('formatTokenSourceLabel formats dotenv, secrets, and empty states cleanly', () => {
  assert.equal(formatTokenSourceLabel(false, 'none', null), 'Belum diatur');
  assert.equal(formatTokenSourceLabel(true, 'dotenv', '••••9999'), 'Tersimpan di .env (••••9999)');
  assert.equal(formatTokenSourceLabel(true, 'secrets', '••••1234'), 'Aktif dari Secrets (••••1234)');
});

test('getBotStateDescriptor returns stopped when bot_enabled is false', () => {
  const desc = getBotStateDescriptor({
    ...baseStatus,
    bot_enabled: false,
    bot_state: 'stopped',
    bot_pid: null,
  });
  assert.equal(desc.state, 'stopped');
  assert.equal(desc.tone, 'neutral');
});

test('getBotStateDescriptor returns online with bot_user when bot_alive is true', () => {
  const desc = getBotStateDescriptor({
    ...baseStatus,
    status: 'ok',
    bot_alive: true,
    bot_state: 'online',
    bot_user: 'kenV1#0001',
  });
  assert.equal(desc.state, 'online');
  assert.equal(desc.tone, 'success');
  assert.match(desc.description, /kenV1#0001/);
});

test('getBotStateDescriptor returns standby when token_configured is false', () => {
  const desc = getBotStateDescriptor({
    ...baseStatus,
    bot_state: 'standby',
    token_configured: false,
  });
  assert.equal(desc.state, 'standby');
  assert.equal(desc.tone, 'warning');
});

test('getBotStateDescriptor prioritizes last_error when enabled', () => {
  const desc = getBotStateDescriptor({
    ...baseStatus,
    bot_state: 'error',
    last_error: 'Token tidak valid',
  });
  assert.equal(desc.state, 'error');
  assert.equal(desc.tone, 'danger');
  assert.equal(desc.description, 'Token tidak valid');
});

test('filterLogs filters by source, warning/error level, and search query', () => {
  const logs: LogEntry[] = [
    { id: 1, ts: '2026-11-22T06:00:00Z', source: 'supervisor', level: 'info', message: 'Proses bot dimulai' },
    { id: 2, ts: '2026-11-22T06:00:01Z', source: 'bot', level: 'warn', message: 'WARNING: DISCORD_TOKEN is not set' },
    { id: 3, ts: '2026-11-22T06:00:02Z', source: 'bot', level: 'error', message: 'LoginFailure: Improper token' },
  ];

  assert.equal(filterLogs(logs, 'all', '').length, 3);
  assert.equal(filterLogs(logs, 'supervisor', '').length, 1);
  assert.equal(filterLogs(logs, 'bot', '').length, 2);
  assert.equal(filterLogs(logs, 'error', '').length, 2);
  assert.equal(filterLogs(logs, 'all', 'improper').length, 1);
});

test('formatUtcTimestamp extracts HH:MM:SS UTC cleanly', () => {
  assert.equal(formatUtcTimestamp('2026-11-22T06:10:05Z'), '06:10:05 UTC');
  assert.equal(formatUtcTimestamp(null), '—');
});

test('canTriggerBotAction prevents concurrent requests while busy', () => {
  assert.equal(canTriggerBotAction(null), true);
  assert.equal(canTriggerBotAction('restart'), false);
});
