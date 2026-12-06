import { useState, type FormEvent } from 'react';
import { Eye, EyeOff, KeyRound, Trash2 } from 'lucide-react';
import {
  formatTokenSourceLabel,
  validateDiscordTokenInput,
  type BotStatusResponse,
} from '../utils/botStatus';

interface TokenConfigPanelProps {
  status: BotStatusResponse;
  saving: boolean;
  onSaveToken: (token: string) => Promise<boolean>;
  onClearToken: () => Promise<boolean>;
}

export function TokenConfigPanel({
  status,
  saving,
  onSaveToken,
  onClearToken,
}: TokenConfigPanelProps) {
  const [tokenInput, setTokenInput] = useState('');
  const [showToken, setShowToken] = useState(false);
  const [validationError, setValidationError] = useState<string | null>(null);
  const [feedback, setFeedback] = useState<string | null>(null);

  const sourceLabel = formatTokenSourceLabel(
    status.token_configured,
    status.token_source,
    status.token_preview,
  );

  const handleSubmit = async (e: FormEvent<HTMLFormElement>) => {
    e.preventDefault();
    setFeedback(null);
    const check = validateDiscordTokenInput(tokenInput);
    if (!check.valid) {
      setValidationError(check.error);
      return;
    }
    setValidationError(null);
    const ok = await onSaveToken(check.cleaned);
    if (ok) {
      setTokenInput('');
      setShowToken(false);
      setFeedback(
        status.bot_enabled
          ? 'DISCORD_TOKEN disimpan ke .env dan bot sedang diterapkan.'
          : 'DISCORD_TOKEN disimpan ke .env. Nyalakan toggle bot untuk menghubungkan.',
      );
    }
  };

  const handleClear = async () => {
    setValidationError(null);
    setFeedback(null);
    const ok = await onClearToken();
    if (ok) {
      setFeedback('Token dari .env dikosongkan.');
    }
  };

  return (
    <section
      id="token"
      aria-labelledby="token-config-heading"
      className="rounded-xl border border-[#27272D] bg-[#141417] p-6"
    >
      <div className="flex flex-col gap-1.5 sm:flex-row sm:items-center sm:justify-between">
        <div>
          <h2
            id="token-config-heading"
            className="font-display text-base font-semibold text-zinc-50"
          >
            Konfigurasi Token Bot (DISCORD_TOKEN)
          </h2>
          <p className="mt-0.5 text-xs text-zinc-400">
            Khusus variabel <code className="font-mono text-zinc-300">DISCORD_TOKEN</code>. Tekan Enter untuk menyimpan dan langsung menerapkan ke bot.
          </p>
        </div>

        <div className="text-xs font-mono tabular-nums text-zinc-300 shrink-0">
          Status:{' '}
          <span className={status.token_configured ? 'text-emerald-400' : 'text-amber-400'}>
            {sourceLabel}
          </span>
        </div>
      </div>

      <form onSubmit={(e) => void handleSubmit(e)} className="mt-4 flex flex-col gap-3 sm:flex-row sm:items-center">
        <div className="relative flex-1">
          <label htmlFor="discord-token-input" className="sr-only">
            Masukkan DISCORD_TOKEN
          </label>
          <KeyRound
            className="pointer-events-none absolute left-3.5 top-1/2 h-4 w-4 -translate-y-1/2 text-zinc-500"
            aria-hidden="true"
          />
          <input
            id="discord-token-input"
            type={showToken ? 'text' : 'password'}
            value={tokenInput}
            onChange={(e) => {
              setTokenInput(e.target.value);
              if (validationError) setValidationError(null);
              if (feedback) setFeedback(null);
            }}
            placeholder="Tempel DISCORD_TOKEN baru lalu tekan Enter..."
            autoComplete="off"
            spellCheck={false}
            disabled={saving}
            className="h-11 w-full rounded-lg border border-[#27272D] bg-[#0A0A0C] pl-10 pr-11 font-mono text-sm text-zinc-100 placeholder:font-sans placeholder:text-zinc-500 focus:border-amber-500/70 focus:outline-none disabled:opacity-60"
          />
          <button
            type="button"
            onClick={() => setShowToken((prev) => !prev)}
            aria-label={showToken ? 'Sembunyikan token' : 'Tampilkan token'}
            className="absolute right-2 top-1/2 flex h-8 w-8 -translate-y-1/2 items-center justify-center rounded-md text-zinc-400 hover:bg-[#1B1B20] hover:text-zinc-200 focus-visible:outline-2 focus-visible:outline-amber-400"
          >
            {showToken ? (
              <EyeOff className="h-4 w-4" aria-hidden="true" />
            ) : (
              <Eye className="h-4 w-4" aria-hidden="true" />
            )}
          </button>
        </div>

        <div className="flex items-center gap-2.5 shrink-0">
          <button
            type="submit"
            disabled={saving}
            className="inline-flex min-h-[44px] items-center justify-center rounded-lg bg-amber-500 px-5 py-2 text-sm font-semibold text-zinc-950 transition-colors hover:bg-amber-400 disabled:cursor-not-allowed disabled:opacity-55 whitespace-nowrap shrink-0 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-amber-300"
          >
            {saving ? 'Menyimpan...' : 'Simpan Token'}
          </button>

          {status.token_source === 'dotenv' ? (
            <button
              type="button"
              onClick={() => void handleClear()}
              disabled={saving}
              aria-label="Hapus token dari .env"
              className="inline-flex min-h-[44px] items-center gap-1.5 rounded-lg border border-[#27272D] bg-[#1B1B20] px-3.5 py-2 text-sm font-medium text-zinc-300 transition-colors hover:border-red-500/40 hover:text-red-300 disabled:cursor-not-allowed disabled:opacity-50 whitespace-nowrap shrink-0 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-amber-400"
            >
              <Trash2 className="h-4 w-4" aria-hidden="true" />
              <span>Hapus .env</span>
            </button>
          ) : null}
        </div>
      </form>

      {validationError ? (
        <p role="alert" className="mt-2.5 text-xs font-medium text-red-400">
          {validationError}
        </p>
      ) : feedback ? (
        <p role="status" className="mt-2.5 text-xs font-medium text-emerald-400">
          {feedback}
        </p>
      ) : null}
    </section>
  );
}
