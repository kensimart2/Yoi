import { useMemo, useState } from 'react';
import { Search, Trash2 } from 'lucide-react';
import {
  filterLogs,
  formatUtcTimestamp,
  type LogEntry,
  type LogFilter,
} from '../utils/botStatus';

interface LogConsoleProps {
  logs: LogEntry[];
  onClearLogs: () => void;
  clearing: boolean;
}

export function LogConsole({ logs, onClearLogs, clearing }: LogConsoleProps) {
  const [sourceFilter, setSourceFilter] = useState<LogFilter>('all');
  const [searchQuery, setSearchQuery] = useState('');

  const visibleLogs = useMemo(
    () => filterLogs(logs, sourceFilter, searchQuery),
    [logs, sourceFilter, searchQuery],
  );

  const filterTabs: { id: LogFilter; label: string }[] = [
    { id: 'all', label: 'Semua' },
    { id: 'bot', label: 'Bot' },
    { id: 'supervisor', label: 'Supervisor' },
    { id: 'error', label: 'Peringatan' },
  ];

  const levelClass = (level: string) => {
    if (level === 'error') return 'text-red-400';
    if (level === 'warn') return 'text-amber-400';
    return 'text-zinc-400';
  };

  return (
    <section
      id="log"
      aria-labelledby="log-console-heading"
      className="flex h-full flex-col rounded-xl border border-[#27272D] bg-[#141417]"
    >
      <div className="space-y-3 border-b border-[#27272D] px-5 py-4">
        <div className="flex flex-wrap items-baseline justify-between gap-2">
          <h2
            id="log-console-heading"
            className="font-display text-base font-semibold text-zinc-50"
          >
            Log Proses Langsung
          </h2>
          <p className="text-xs text-zinc-400 font-mono tabular-nums">
            Menampilkan {visibleLogs.length} dari {logs.length} baris
          </p>
        </div>

        <div className="flex flex-wrap items-center justify-between gap-2.5">
          <div
            role="group"
            aria-label="Filter sumber log"
            className="inline-flex items-center gap-1 rounded-lg border border-[#27272D] bg-[#0A0A0C] p-1"
          >
            {filterTabs.map((tab) => {
              const active = sourceFilter === tab.id;
              return (
                <button
                  key={tab.id}
                  type="button"
                  onClick={() => setSourceFilter(tab.id)}
                  className={`min-h-[32px] rounded-md px-3 py-1 text-xs font-medium transition-colors whitespace-nowrap shrink-0 focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-amber-400 ${
                    active
                      ? 'bg-[#1B1B20] text-zinc-50'
                      : 'text-zinc-400 hover:text-zinc-100'
                  }`}
                >
                  {tab.label}
                </button>
              );
            })}
          </div>

          <div className="flex flex-1 items-center gap-2 sm:flex-initial">
            <div className="relative min-w-[160px] flex-1 sm:w-48 sm:flex-initial">
              <label htmlFor="log-search-input" className="sr-only">
                Cari log proses
              </label>
              <Search
                className="pointer-events-none absolute left-3 top-1/2 h-3.5 w-3.5 -translate-y-1/2 text-zinc-500"
                aria-hidden="true"
              />
              <input
                id="log-search-input"
                type="search"
                value={searchQuery}
                onChange={(e) => setSearchQuery(e.target.value)}
                placeholder="Cari log..."
                className="h-9 w-full rounded-lg border border-[#27272D] bg-[#0A0A0C] pl-8 pr-3 text-xs text-zinc-100 placeholder:text-zinc-500 focus:border-amber-500/60 focus:outline-none"
              />
            </div>

            <button
              type="button"
              onClick={onClearLogs}
              disabled={clearing || logs.length === 0}
              className="inline-flex min-h-[36px] items-center gap-1.5 rounded-lg border border-[#27272D] bg-[#1B1B20] px-3 py-1.5 text-xs font-medium text-zinc-300 transition-colors hover:border-zinc-600 hover:text-zinc-100 disabled:cursor-not-allowed disabled:opacity-45 whitespace-nowrap shrink-0 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-amber-400"
            >
              <Trash2 className="h-3.5 w-3.5" aria-hidden="true" />
              <span>Bersihkan</span>
            </button>
          </div>
        </div>
      </div>

      {visibleLogs.length === 0 ? (
        <div className="flex flex-1 flex-col items-center justify-center px-5 py-10 text-center">
          <p className="text-sm font-medium text-zinc-300">
            {logs.length === 0
              ? 'Belum ada log proses yang tercatat.'
              : 'Tidak ada baris log yang cocok dengan filter saat ini.'}
          </p>
          {searchQuery || sourceFilter !== 'all' ? (
            <button
              type="button"
              onClick={() => {
                setSearchQuery('');
                setSourceFilter('all');
              }}
              className="mt-3 inline-flex min-h-[36px] items-center rounded-lg border border-[#27272D] bg-[#1B1B20] px-3 py-1.5 text-xs font-medium text-zinc-200 hover:bg-[#24242B]"
            >
              Reset Filter Log
            </button>
          ) : null}
        </div>
      ) : (
        <div className="max-h-[348px] flex-1 overflow-y-auto divide-y divide-[#27272D]/60 bg-[#0A0A0C]/60 font-mono text-xs">
          {visibleLogs.slice().reverse().map((entry) => (
            <div
              key={entry.id}
              className="flex flex-col gap-1 px-5 py-2.5 sm:flex-row sm:items-baseline sm:gap-4 hover:bg-[#1B1B20]/45"
            >
              <span className="shrink-0 text-zinc-500 tabular-nums">
                {formatUtcTimestamp(entry.ts)}
              </span>
              <span className={`shrink-0 uppercase tracking-wider text-[11px] font-semibold ${levelClass(entry.level)}`}>
                {entry.source}
              </span>
              <span
                className={`min-w-0 flex-1 break-words ${
                  entry.level === 'error'
                    ? 'text-red-300'
                    : entry.level === 'warn'
                      ? 'text-amber-200'
                      : 'text-zinc-200'
                }`}
              >
                {entry.message}
              </span>
            </div>
          ))}
        </div>
      )}
    </section>
  );
}
