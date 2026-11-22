import {
  CheckCircle2,
  Clock,
  Power,
  RefreshCw,
  RotateCw,
  ShieldAlert,
} from 'lucide-react';
import {
  formatUtcTimestamp,
  getBotStateDescriptor,
  type BotStatusResponse,
} from '../utils/botStatus';

interface BotControlPanelProps {
  status: BotStatusResponse;
  pendingAction: 'toggle' | 'restart' | 'refresh' | 'token' | null;
  onToggle: (nextEnabled: boolean) => void;
  onRestart: () => void;
  onRefreshData: () => void;
}

export function BotControlPanel({
  status,
  pendingAction,
  onToggle,
  onRestart,
  onRefreshData,
}: BotControlPanelProps) {
  const descriptor = getBotStateDescriptor(status);
  const busy = pendingAction === 'toggle' || pendingAction === 'restart' || pendingAction === 'token';
  const enabled = status.bot_enabled;

  const renderStateIcon = () => {
    switch (descriptor.state) {
      case 'online':
        return <CheckCircle2 className="h-5 w-5 text-emerald-400 shrink-0" aria-hidden="true" />;
      case 'error':
        return <ShieldAlert className="h-5 w-5 text-red-400 shrink-0" aria-hidden="true" />;
      case 'stopped':
        return <Power className="h-5 w-5 text-zinc-400 shrink-0" aria-hidden="true" />;
      case 'standby':
      case 'starting':
      case 'restarting':
        return <Clock className="h-5 w-5 text-amber-400 shrink-0" aria-hidden="true" />;
    }
  };

  const stateTextColor =
    descriptor.tone === 'success'
      ? 'text-emerald-400'
      : descriptor.tone === 'danger'
        ? 'text-red-400'
        : descriptor.tone === 'warning'
          ? 'text-amber-400'
          : 'text-zinc-300';

  return (
    <section
      aria-labelledby="bot-control-heading"
      className="rounded-xl border border-[#27272D] bg-[#141417] p-6"
    >
      <div className="flex flex-col gap-6 lg:flex-row lg:items-center lg:justify-between">
        <div className="min-w-0 flex-1 space-y-2">
          <div className="flex flex-wrap items-center gap-x-2.5 gap-y-1 text-xs font-medium text-zinc-400">
            <span>Bot Discord</span>
            <span aria-hidden="true">·</span>
            <span className="font-mono tabular-nums">
              Supervisor PID {status.supervisor_pid}
            </span>
            {status.last_action ? (
              <>
                <span aria-hidden="true">·</span>
                <span>
                  {status.last_action} ({formatUtcTimestamp(status.last_action_at)})
                </span>
              </>
            ) : null}
          </div>

          <div className="flex items-start gap-3">
            <div className="mt-1">{renderStateIcon()}</div>
            <h1
              id="bot-control-heading"
              className="font-display text-2xl font-bold tracking-tight text-zinc-50 sm:text-[26px] text-balance"
            >
              <span>Status: </span>
              <span className={`inline-block whitespace-nowrap ${stateTextColor}`}>
                {descriptor.label}
              </span>
            </h1>
          </div>

          <p className="max-w-2xl text-sm leading-relaxed text-zinc-300">
            {descriptor.description}
          </p>
        </div>

        <div className="flex flex-wrap items-center gap-3 shrink-0">
          <div className="flex items-center gap-3 pr-2 sm:border-r sm:border-[#27272D] sm:pr-4">
            <div className="text-left">
              <div id="bot-power-label" className="text-xs font-medium text-zinc-400">
                Daya Bot
              </div>
              <div className="text-sm font-semibold text-zinc-100 whitespace-nowrap">
                {pendingAction === 'toggle'
                  ? enabled
                    ? 'Mematikan...'
                    : 'Menyalakan...'
                  : enabled
                    ? 'Menyala (ON)'
                    : 'Mati (OFF)'}
              </div>
            </div>

            <button
              type="button"
              role="switch"
              aria-checked={enabled}
              aria-labelledby="bot-power-label"
              aria-label={enabled ? 'Matikan Bot Discord' : 'Nyalakan Bot Discord'}
              disabled={busy}
              onClick={() => onToggle(!enabled)}
              className={`relative inline-flex h-8 w-14 shrink-0 cursor-pointer items-center rounded-full border transition-colors focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-amber-400 disabled:cursor-not-allowed disabled:opacity-50 ${
                enabled
                  ? 'border-emerald-500/70 bg-emerald-600'
                  : 'border-[#32323A] bg-[#1B1B20]'
              }`}
            >
              <span
                className={`inline-block h-6 w-6 rounded-full bg-white shadow-sm transition-transform duration-150 ${
                  enabled ? 'translate-x-7' : 'translate-x-1'
                }`}
              />
            </button>
          </div>

          <button
            type="button"
            onClick={onRestart}
            disabled={busy}
            className="inline-flex min-h-[44px] items-center gap-2 rounded-lg border border-amber-500/40 bg-amber-500/12 px-4 py-2 text-sm font-semibold text-amber-300 transition-colors hover:bg-amber-500/20 disabled:cursor-not-allowed disabled:opacity-50 whitespace-nowrap shrink-0 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-amber-400"
          >
            <RotateCw
              className={`h-4 w-4 ${pendingAction === 'restart' ? 'animate-spin' : ''}`}
              aria-hidden="true"
            />
            <span>{pendingAction === 'restart' ? 'Merestart Bot...' : 'Refresh / Restart Bot'}</span>
          </button>

          <button
            type="button"
            onClick={onRefreshData}
            disabled={pendingAction !== null}
            aria-label="Segarkan status monitor"
            className="inline-flex min-h-[44px] items-center gap-2 rounded-lg border border-[#27272D] bg-[#1B1B20] px-3.5 py-2 text-sm font-medium text-zinc-200 transition-colors hover:border-zinc-600 hover:bg-[#24242B] disabled:cursor-not-allowed disabled:opacity-50 whitespace-nowrap shrink-0 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-amber-400"
          >
            <RefreshCw
              className={`h-4 w-4 ${pendingAction === 'refresh' ? 'animate-spin' : ''}`}
              aria-hidden="true"
            />
            <span>Muat Ulang</span>
          </button>
        </div>
      </div>

      {status.last_error && enabled ? (
        <div
          role="alert"
          className="mt-5 flex items-start gap-3 border-t border-[#27272D] pt-4 text-sm text-red-300"
        >
          <ShieldAlert className="mt-0.5 h-4 w-4 shrink-0 text-red-400" aria-hidden="true" />
          <p className="font-mono text-xs leading-relaxed break-words">{status.last_error}</p>
        </div>
      ) : null}
    </section>
  );
}
