import {
  formatDuration,
  formatTokenSourceLabel,
  formatUtcTimestamp,
  type BotStatusResponse,
} from '../utils/botStatus';

interface RuntimeDetailsTableProps {
  status: BotStatusResponse;
}

export function RuntimeDetailsTable({ status }: RuntimeDetailsTableProps) {
  const tokenLabel = formatTokenSourceLabel(
    status.token_configured,
    status.token_source,
    status.token_preview,
  );

  const rows: { label: string; value: string; accent?: string }[] = [
    {
      label: 'Akun Bot Discord',
      value: status.bot_user || (status.token_configured ? 'Menunggu handshake Gateway' : 'Belum terhubung'),
      accent: status.bot_user ? 'text-emerald-400' : 'text-zinc-300',
    },
    {
      label: 'Sumber DISCORD_TOKEN',
      value: tokenLabel,
      accent: status.token_configured ? 'text-emerald-400' : 'text-amber-400',
    },
    {
      label: 'Runtime Lune / Luau',
      value: status.lune_ready ? 'Lune 0.10.5 siap' : 'Tidak ditemukan',
      accent: status.lune_ready ? 'text-emerald-400' : 'text-red-400',
    },
    {
      label: 'Uptime Server Keep-Alive',
      value: formatDuration(status.uptime_s),
    },
    {
      label: 'Versi Python',
      value: status.python,
    },
    {
      label: 'Platform & Host',
      value: `${status.platform} · ${status.hostname}`,
    },
    {
      label: 'Total Restart Sesi',
      value: `${status.restart_count} kali`,
    },
    {
      label: 'Waktu Server UTC',
      value: formatUtcTimestamp(status.server_time_utc),
    },
  ];

  return (
    <section
      id="lingkungan"
      aria-labelledby="runtime-details-heading"
      className="flex h-full flex-col rounded-xl border border-[#27272D] bg-[#141417]"
    >
      <div className="border-b border-[#27272D] px-5 py-4">
        <h2
          id="runtime-details-heading"
          className="font-display text-base font-semibold text-zinc-50"
        >
          Informasi Sistem
        </h2>
        <p className="mt-0.5 text-xs text-zinc-400">
          Status runtime supervisor, engine Lua/Luau, dan konfigurasi token.
        </p>
      </div>

      <div className="flex-1 overflow-x-auto">
        <table className="w-full border-collapse text-sm">
          <tbody className="divide-y divide-[#27272D]/80">
            {rows.map((row) => (
              <tr key={row.label} className="transition-colors hover:bg-[#1B1B20]/70">
                <th
                  scope="row"
                  className="px-5 py-3 text-left font-medium text-zinc-300 whitespace-nowrap"
                >
                  {row.label}
                </th>
                <td
                  className={`px-5 py-3 text-right font-mono text-xs sm:text-sm tabular-nums ${
                    row.accent || 'text-zinc-100'
                  }`}
                >
                  {row.value}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </section>
  );
}
