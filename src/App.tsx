import { useCallback, useEffect, useRef, useState } from 'react';
import { AlertCircle, RefreshCw } from 'lucide-react';
import { BotControlPanel } from './components/BotControlPanel';
import { LogConsole } from './components/LogConsole';
import { RuntimeDetailsTable } from './components/RuntimeDetailsTable';
import { TelemetryStrip } from './components/TelemetryStrip';
import { TokenConfigPanel } from './components/TokenConfigPanel';
import { TopBar, type ActiveSection } from './components/TopBar';
import { canTriggerBotAction, type BotStatusResponse } from './utils/botStatus';

const POLL_INTERVAL_MS = 2000;

export default function App() {
  const [status, setStatus] = useState<BotStatusResponse | null>(null);
  const [loading, setLoading] = useState(true);
  const [fetchError, setFetchError] = useState<string | null>(null);
  const [pendingAction, setPendingAction] = useState<'toggle' | 'restart' | 'refresh' | 'token' | null>(null);
  const [clearingLogs, setClearingLogs] = useState(false);
  const [activeSection, setActiveSection] = useState<ActiveSection>('kontrol');

  const mutationInFlightRef = useRef(false);

  const fetchStatus = useCallback(async (manual = false) => {
    if (mutationInFlightRef.current && !manual) {
      return;
    }
    if (manual) {
      setPendingAction((prev) => prev ?? 'refresh');
    }
    try {
      const res = await fetch('/api/status', { cache: 'no-store' });
      if (!res.ok) {
        throw new Error(`HTTP ${res.status}`);
      }
      const data = (await res.json()) as BotStatusResponse;
      if (!mutationInFlightRef.current) {
        setStatus(data);
      }
      setFetchError(null);
    } catch (err) {
      const msg = err instanceof Error ? err.message : 'Gagal terhubung ke server monitor';
      setFetchError(`Tidak dapat memuat status dari server (${msg}).`);
    } finally {
      setLoading(false);
      if (manual) {
        setPendingAction((prev) => (prev === 'refresh' ? null : prev));
      }
    }
  }, []);

  useEffect(() => {
    void fetchStatus(false);
    const timer = window.setInterval(() => {
      void fetchStatus(false);
    }, POLL_INTERVAL_MS);
    return () => window.clearInterval(timer);
  }, [fetchStatus]);

  const handleToggle = useCallback(async (nextEnabled: boolean) => {
    if (!canTriggerBotAction(pendingAction)) return;
    mutationInFlightRef.current = true;
    setPendingAction('toggle');
    try {
      const res = await fetch('/api/bot/toggle', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ enabled: nextEnabled }),
      });
      if (!res.ok) {
        throw new Error(`HTTP ${res.status}`);
      }
      const updated = (await res.json()) as BotStatusResponse;
      setStatus(updated);
      setFetchError(null);
    } catch (err) {
      const msg = err instanceof Error ? err.message : 'Permintaan gagal';
      setFetchError(`Gagal mengubah status bot (${msg}).`);
    } finally {
      mutationInFlightRef.current = false;
      setPendingAction(null);
    }
  }, [pendingAction]);

  const handleRestart = useCallback(async () => {
    if (!canTriggerBotAction(pendingAction)) return;
    mutationInFlightRef.current = true;
    setPendingAction('restart');
    try {
      const res = await fetch('/api/bot/restart', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({}),
      });
      if (!res.ok) {
        throw new Error(`HTTP ${res.status}`);
      }
      const updated = (await res.json()) as BotStatusResponse;
      setStatus(updated);
      setFetchError(null);
    } catch (err) {
      const msg = err instanceof Error ? err.message : 'Permintaan gagal';
      setFetchError(`Gagal merestart bot (${msg}).`);
    } finally {
      mutationInFlightRef.current = false;
      setPendingAction(null);
    }
  }, [pendingAction]);

  const handleSaveToken = useCallback(async (token: string): Promise<boolean> => {
    if (!canTriggerBotAction(pendingAction)) return false;
    mutationInFlightRef.current = true;
    setPendingAction('token');
    try {
      const res = await fetch('/api/bot/token', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ token }),
      });
      const payload = await res.json();
      if (!res.ok) {
        const errMsg = typeof payload?.error === 'string' ? payload.error : `HTTP ${res.status}`;
        throw new Error(errMsg);
      }
      setStatus(payload as BotStatusResponse);
      setFetchError(null);
      return true;
    } catch (err) {
      const msg = err instanceof Error ? err.message : 'Permintaan gagal';
      setFetchError(`Gagal menyimpan DISCORD_TOKEN (${msg}).`);
      return false;
    } finally {
      mutationInFlightRef.current = false;
      setPendingAction(null);
    }
  }, [pendingAction]);

  const handleClearToken = useCallback(async (): Promise<boolean> => {
    if (!canTriggerBotAction(pendingAction)) return false;
    mutationInFlightRef.current = true;
    setPendingAction('token');
    try {
      const res = await fetch('/api/bot/token/clear', { method: 'POST' });
      if (!res.ok) {
        throw new Error(`HTTP ${res.status}`);
      }
      const updated = (await res.json()) as BotStatusResponse;
      setStatus(updated);
      setFetchError(null);
      return true;
    } catch (err) {
      const msg = err instanceof Error ? err.message : 'Permintaan gagal';
      setFetchError(`Gagal menghapus token dari .env (${msg}).`);
      return false;
    } finally {
      mutationInFlightRef.current = false;
      setPendingAction(null);
    }
  }, [pendingAction]);

  const handleClearLogs = useCallback(async () => {
    setClearingLogs(true);
    try {
      const res = await fetch('/api/bot/logs/clear', { method: 'POST' });
      if (!res.ok) {
        throw new Error(`HTTP ${res.status}`);
      }
      const updated = (await res.json()) as BotStatusResponse;
      setStatus(updated);
      setFetchError(null);
    } catch (err) {
      const msg = err instanceof Error ? err.message : 'Permintaan gagal';
      setFetchError(`Gagal membersihkan log (${msg}).`);
    } finally {
      setClearingLogs(false);
    }
  }, []);

  return (
    <div className="min-h-screen bg-[#0A0A0C] text-zinc-100">
      <TopBar
        activeSection={activeSection}
        onNavigate={setActiveSection}
        onRestart={() => void handleRestart()}
        isRestarting={pendingAction === 'restart'}
        disabled={loading || pendingAction === 'toggle' || pendingAction === 'restart' || pendingAction === 'token'}
      />

      <main id="kontrol" className="mx-auto max-w-[1120px] space-y-5 px-4 py-6 sm:px-6 sm:py-8">
        {fetchError ? (
          <div
            role="alert"
            className="flex flex-col gap-3 rounded-xl border border-red-500/40 bg-red-950/30 px-5 py-4 text-sm text-red-200 sm:flex-row sm:items-center sm:justify-between"
          >
            <div className="flex items-center gap-2.5">
              <AlertCircle className="h-4 w-4 shrink-0 text-red-400" aria-hidden="true" />
              <span>{fetchError}</span>
            </div>
            <button
              type="button"
              onClick={() => void fetchStatus(true)}
              className="inline-flex min-h-[36px] items-center gap-1.5 self-start rounded-lg border border-red-400/40 px-3 py-1.5 text-xs font-semibold text-red-100 hover:bg-red-900/40 sm:self-auto"
            >
              <RefreshCw className="h-3.5 w-3.5" aria-hidden="true" />
              <span>Coba Lagi</span>
            </button>
          </div>
        ) : null}

        {loading && !status ? (
          <div className="space-y-5" aria-busy="true" aria-label="Memuat status server">
            <div className="h-40 rounded-xl border border-[#27272D] bg-[#141417]" />
            <div className="grid grid-cols-1 gap-px rounded-xl border border-[#27272D] bg-[#141417] sm:grid-cols-2 lg:grid-cols-4">
              <div className="h-24" />
              <div className="h-24" />
              <div className="h-24" />
              <div className="h-24" />
            </div>
            <div className="h-36 rounded-xl border border-[#27272D] bg-[#141417]" />
            <div className="h-64 rounded-xl border border-[#27272D] bg-[#141417]" />
          </div>
        ) : status ? (
          <>
            <BotControlPanel
              status={status}
              pendingAction={pendingAction}
              onToggle={(nextEnabled) => void handleToggle(nextEnabled)}
              onRestart={() => void handleRestart()}
              onRefreshData={() => void fetchStatus(true)}
            />

            <TelemetryStrip status={status} />

            <TokenConfigPanel
              status={status}
              saving={pendingAction === 'token'}
              onSaveToken={handleSaveToken}
              onClearToken={handleClearToken}
            />

            <div className="grid grid-cols-1 items-stretch gap-5 lg:grid-cols-12">
              <div className="lg:col-span-5">
                <RuntimeDetailsTable status={status} />
              </div>
              <div className="lg:col-span-7">
                <LogConsole
                  logs={status.logs || []}
                  onClearLogs={() => void handleClearLogs()}
                  clearing={clearingLogs}
                />
              </div>
            </div>
          </>
        ) : null}
      </main>
    </div>
  );
}
