import { RotateCw } from 'lucide-react';

export type ActiveSection = 'kontrol' | 'token' | 'log';

interface TopBarProps {
  activeSection: ActiveSection;
  onNavigate: (section: ActiveSection) => void;
  onRestart: () => void;
  isRestarting: boolean;
  disabled: boolean;
}

export function TopBar({
  activeSection,
  onNavigate,
  onRestart,
  isRestarting,
  disabled,
}: TopBarProps) {
  const navItems: { id: ActiveSection; label: string; href: string }[] = [
    { id: 'kontrol', label: 'Kontrol', href: '#kontrol' },
    { id: 'token', label: 'Token', href: '#token' },
    { id: 'log', label: 'Log & Sistem', href: '#log' },
  ];

  return (
    <header className="sticky top-0 z-20 border-b border-[#27272D] bg-[#0A0A0C]/90 backdrop-blur-md">
      <div className="mx-auto flex max-w-[1120px] items-center justify-between gap-8 px-4 py-3.5 sm:px-6">
        <a
          href="#kontrol"
          onClick={() => onNavigate('kontrol')}
          className="font-display text-lg font-bold tracking-tight text-zinc-50 whitespace-nowrap shrink-0 focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-amber-400"
        >
          kenV1 · envlogger
        </a>

        <nav
          aria-label="Navigasi konsol"
          className="hidden md:flex items-center gap-6 text-sm font-medium"
        >
          {navItems.map((item) => {
            const isActive = activeSection === item.id;
            return (
              <a
                key={item.id}
                href={item.href}
                onClick={() => onNavigate(item.id)}
                className={`py-1.5 border-b-2 transition-colors whitespace-nowrap shrink-0 focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-amber-400 ${
                  isActive
                    ? 'border-amber-400 text-zinc-50'
                    : 'border-transparent text-zinc-400 hover:text-zinc-100'
                }`}
              >
                {item.label}
              </a>
            );
          })}
        </nav>

        <div className="shrink-0">
          <button
            type="button"
            onClick={onRestart}
            disabled={disabled}
            aria-label="Restart Bot"
            className="inline-flex min-h-[40px] items-center gap-2 rounded-lg bg-amber-500 px-4 py-2 text-sm font-semibold text-zinc-950 transition-colors hover:bg-amber-400 disabled:cursor-not-allowed disabled:opacity-55 whitespace-nowrap shrink-0 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-amber-300"
          >
            <RotateCw
              className={`h-4 w-4 ${isRestarting ? 'animate-spin' : ''}`}
              aria-hidden="true"
            />
            <span>{isRestarting ? 'Merestart...' : 'Restart Bot'}</span>
          </button>
        </div>
      </div>
    </header>
  );
}
