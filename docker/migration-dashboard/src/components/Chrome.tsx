import type { DisplayStatus } from "../hooks/useLiveRun";

interface Props {
  status: DisplayStatus;
}

const STATUS_TONES: Record<DisplayStatus, { label: string; tone: string }> = {
  running: { label: "Migrating", tone: "running" },
  paused: { label: "Paused", tone: "paused" },
  done: { label: "Migration done", tone: "done" },
  failed: { label: "Failed", tone: "failed" },
  idle: { label: "Idle", tone: "idle" },
};

export function Chrome({ status }: Props) {
  const s = STATUS_TONES[status] ?? STATUS_TONES.idle;
  return (
    <div className="chrome">
      <div className="chrome-left">
        <div className="brand">
          <span className="brand-name">Migration Tool</span>
        </div>
        <span className="brand-tagline">
          AI-assisted migration to ClickHouse Cloud
        </span>
      </div>
      <div className="chrome-right">
        <span className="chrome-status-pill" data-tone={s.tone}>
          <span className="dot" />
          {s.label}
        </span>
        <span style={{ fontFamily: "var(--font-mono)" }}>
          admin@playground.local
        </span>
      </div>
    </div>
  );
}
