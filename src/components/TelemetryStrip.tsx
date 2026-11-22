import { formatDuration, getBotStateDescriptor, type BotStatusResponse } from '../utils/botStatus';

interface TelemetryStripProps {
  status: BotStatusResponse;
}

export function TelemetryStrip({ status }: TelemetryStripProps) {
  const descriptor = getBotStateDescriptor(status);

  const metrics = [
    {
      label: 'Status Proses',
      value: descriptor.label,
      hint: status.bot_alive ? 'Gateway terhubung' : status.bot_enabled ? 'Supervisor aktif' : 'Proses dihentikan',
      tone: descriptor.tone,
    },
    {
      label: 'Uptime Bot',
      value: status.bot_enabled && status.bot_pid ? formatDuration(status.bot_uptime_s) : '—',
      hint: `Server ${formatDuration(status.uptime_s)}`,
      tone: 'neutral' as const,
    },
    {
      label: 'PID Proses Bot',
      value: status.bot_pid !== null ? String(status.bot_pid) : '—',
      hint: `Supervisor #${status.supervisor_pid}`,
      tone: 'neutral' as const,
    },
    {
      label: 'Memori & Restart',
      value: `${status.memory_mb} MB`,
      hint: `${status.restart_count}x restart sesi ini`,
      tone: 'neutral' as const,
    },
  ];

  return (
    <section aria-label="Metrik utama bot">
      <div className="grid grid-cols-1 divide-y divide-[#27272D] rounded-xl border border-[#27272D] bg-[#141417] sm:grid-cols-2 sm:divide-y-0 lg:grid-cols-4 lg:divide-x">
        {metrics.map((item, idx) => {
          const valColor =
            item.tone === 'success'
              ? 'text-emerald-400'
              : item.tone === 'warning'
                ? 'text-amber-400'
                : item.tone === 'danger'
                  ? 'text-red-400'
                  : 'text-zinc-50';

          const smBorder =
            idx === 1
              ? 'sm:border-l sm:border-[#27272D] lg:border-l-0'
              : idx === 2
                ? 'sm:border-t sm:border-[#27272D] lg:border-t-0'
                : idx === 3
                  ? 'sm:border-t sm:border-l sm:border-[#27272D] lg:border-t-0'
                  : '';

          return (
            <div key={item.label} className={`px-5 py-4 ${smBorder}`}>
              <div className="text-xs font-medium text-zinc-400">{item.label}</div>
              <div className={`mt-1.5 font-mono text-lg font-semibold tabular-nums ${valColor}`}>
                {item.value}
              </div>
              <div className="mt-1 text-xs text-zinc-400 font-mono tabular-nums">
                {item.hint}
              </div>
            </div>
          );
        })}
      </div>
    </section>
  );
}
