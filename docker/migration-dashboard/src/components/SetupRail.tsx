/**
 * Setup → Conversation → Steps. Three CollapsibleBlocks stacked.
 *
 * Ported from setup-rail.jsx, with:
 *   - Source dropdown populated from /api/mk/sources
 *   - Database input editable, defaulted from the picked source
 *   - Queries button opens the OlapQueriesDialog modal
 *   - Conversation dropdown shows recent chats; selection navigates iframe
 *   - Step tiles fire prompts into the iframe via existing chatInject + prompts
 */
import { useEffect, useRef, useState } from "react";
import type { RefObject } from "react";
import { CollapsibleBlock } from "./CollapsibleBlock";
import { Icon, ICONS } from "./Icon";
import { OlapQueriesDialog } from "./OlapQueriesDialog";
import type { Conversation, SourceMeta, StepId } from "../types";
import { STEPS } from "../types";
import { api } from "../lib/api";
import { useOlapQueries } from "../context/OlapQueriesContext";
import {
  fetchPromptTemplate,
  PromptNotAuthoredError,
  substitutePrompt,
} from "../lib/prompts";
import { injectPromptIntoChat } from "../lib/chatInject";

interface Props {
  /** Status of the run shown in the KPI panel — keeps Migrate Data
   *  highlighted while its background migration is still running. */
  runStatus: string;
  sources: SourceMeta[];
  source: string;
  database: string;
  onSourceChange: (id: string) => void;
  onDatabaseChange: (db: string) => void;

  conversationId: string | null;
  onConversationChange: (next: string | null) => void;

  iframeRef: RefObject<HTMLIFrameElement>;

  collapsedBlocks: { setup: boolean; conversation: boolean; steps: boolean };
  toggleBlock: (key: "setup" | "conversation" | "steps") => void;
}

export function SetupRail({
  sources,
  source,
  database,
  onSourceChange,
  onDatabaseChange,
  conversationId,
  onConversationChange,
  iframeRef,
  runStatus,
  collapsedBlocks,
  toggleBlock,
}: Props) {
  const isC = (key: keyof Props["collapsedBlocks"]) => !!collapsedBlocks[key];

  // ─── Setup block state ─────────────────────────────────────
  const [dialogOpen, setDialogOpen] = useState(false);
  const { queries, isCustom } = useOlapQueries();
  // Drop `--` comment lines first: each query in the sample files is
  // preceded by a comment block, which used to hide the whole chunk.
  const olapCount = queries
    .split("\n")
    .filter((line) => !line.trim().startsWith("--"))
    .join("\n")
    .split(";")
    .filter((s) => s.trim().length > 0).length;

  // Source-database listing: fetched per source via the backend's source
  // connector. `null` = loading. Empty array OR error = fall back to a
  // free-text input so partners with broken creds can still type a name.
  const [dbList, setDbList] = useState<string[] | null>(null);
  const [dbListError, setDbListError] = useState<string | null>(null);
  useEffect(() => {
    if (!source) return;
    let cancelled = false;
    setDbList(null);
    setDbListError(null);
    api
      .listDatabases(source)
      .then((dbs) => {
        if (cancelled) return;
        setDbList(dbs);
        // If the current `database` value isn't in the list, pre-select
        // the first one — saves the partner a click in the common case.
        if (database && !dbs.includes(database) && dbs.length > 0) {
          onDatabaseChange(dbs[0]);
        } else if (!database && dbs.length > 0) {
          onDatabaseChange(dbs[0]);
        }
      })
      .catch((e: unknown) => {
        if (cancelled) return;
        const msg = e instanceof Error ? e.message : String(e);
        setDbList([]);  // signal "empty / error" → free-text fallback
        setDbListError(msg);
      });
    return () => {
      cancelled = true;
    };
    // We intentionally exclude `database` and `onDatabaseChange` from
    // the deps — re-listing should only fire on source change, not on
    // every keystroke (when the fallback input is in use).
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [source]);

  // ─── Conversation block state ──────────────────────────────
  const [convos, setConvos] = useState<Conversation[]>([]);
  useEffect(() => {
    let cancelled = false;
    const tick = () => {
      api
        .listConversations(25)
        .then((next) => {
          if (!cancelled) setConvos(next);
        })
        .catch(() => {});
    };
    tick();
    const id = setInterval(tick, 15_000);
    return () => {
      cancelled = true;
      clearInterval(id);
    };
  }, []);

  // Only this source's conversations — picking another source's chat
  // would send these step prompts to the wrong agent.
  const agentId = sources.find((s) => s.id === source)?.agent_id;
  const sourceConvos = agentId
    ? convos.filter((c) => c.agent_id === agentId)
    : convos;

  // Optional steps (e.g. 7, Convert Procedures) appear only for sources
  // that ship a prompt for them.
  const [optionalSteps, setOptionalSteps] = useState<StepId[]>([]);
  useEffect(() => {
    let cancelled = false;
    setOptionalSteps([]);
    for (const s of STEPS.filter((x) => x.optional)) {
      fetchPromptTemplate(source, s.id)
        .then(() => !cancelled && setOptionalSteps((cur) => [...cur, s.id]))
        .catch(() => {});
    }
    return () => {
      cancelled = true;
    };
  }, [source]);
  const visibleSteps = STEPS.filter((s) => !s.optional || optionalSteps.includes(s.id));

  // ─── Step buttons state ────────────────────────────────────
  const [busyStep, setBusyStep] = useState<StepId | null>(null);
  const [stepError, setStepError] = useState<string | null>(null);

  // ─── Step progress (per conversation) ──────────────────────
  // Steps fired in this conversation, oldest first; the last one is the
  // current step. Stored per conversation so a new conversation starts
  // with clean tiles and a page refresh keeps the colours.
  const stepsKey = conversationId ? `mk:steps:${conversationId}` : null;
  const [fired, setFired] = useState<StepId[]>([]);
  const [firedAt, setFiredAt] = useState(0);
  const [generating, setGenerating] = useState(false);
  const [now, setNow] = useState(() => Date.now());
  const prevStepsKey = useRef<string | null>(stepsKey);
  useEffect(() => {
    const fromNewChat = prevStepsKey.current === null;
    prevStepsKey.current = stepsKey;
    try {
      const stored = stepsKey ? localStorage.getItem(stepsKey) : null;
      if (stepsKey && stored === null && fromNewChat) {
        // A new chat just got its id from LibreChat: keep the step that
        // was fired on /c/new and store it under the real id.
        setFired((cur) => {
          localStorage.setItem(stepsKey, JSON.stringify(cur));
          return cur;
        });
        return;
      }
      setFired(stored ? JSON.parse(stored) : []);
    } catch {
      setFired([]);
    }
  }, [stepsKey]);
  useEffect(() => {
    if (!conversationId) return;
    let cancelled = false;
    const tick = () =>
      api
        .activeChatIds()
        .then((ids) => {
          if (cancelled) return;
          setGenerating(ids.includes(conversationId));
          setNow(Date.now());
        })
        .catch(() => {});
    tick();
    const id = setInterval(tick, 2000);
    return () => {
      cancelled = true;
      clearInterval(id);
    };
  }, [conversationId]);
  const lastStep = fired[fired.length - 1] ?? null;
  // Active while the prompt is being sent, the agent is replying (plus a
  // short grace period before LibreChat registers the job), or — for
  // Migrate Data — while the background migration run is still going.
  const activeStep: StepId | null =
    busyStep ??
    (lastStep &&
    (generating ||
      now - firedAt < 8000 ||
      (lastStep === "migrate-data" && runStatus === "running"))
      ? lastStep
      : null);
  const markFired = (step: StepId) => {
    const next = [...fired.filter((x) => x !== step), step];
    setFired(next);
    const t = Date.now();
    setFiredAt(t);
    setNow(t);
    if (stepsKey) {
      try {
        localStorage.setItem(stepsKey, JSON.stringify(next));
      } catch {
        /* storage unavailable — colours just won't survive a refresh */
      }
    }
  };

  async function fireStep(step: StepId) {
    setBusyStep(step);
    setStepError(null);
    try {
      const template = await fetchPromptTemplate(source, step);
      const prompt = substitutePrompt(template, {
        source,
        database: database || "(unspecified)",
        olapQueries: queries || "-- (no analytical queries provided)",
      });
      const iframe = iframeRef.current;
      if (!iframe) throw new Error("Chat iframe is not ready yet");
      const r = injectPromptIntoChat(iframe, prompt);
      if (!r.ok) throw new Error(r.reason ?? "could not reach the chat textarea");
      markFired(step);
    } catch (e) {
      if (e instanceof PromptNotAuthoredError) {
        setStepError(
          `There is no "${step}" prompt for ${e.source} yet.`,
        );
      } else {
        setStepError(e instanceof Error ? e.message : String(e));
      }
    } finally {
      setBusyStep(null);
    }
  }

  // ─── Render ────────────────────────────────────────────────
  return (
    <div className="bottom-rail">
      <CollapsibleBlock
        title="Setup"
        collapsed={isC("setup")}
        onToggle={() => toggleBlock("setup")}
      >
        <div className="setup-grid">
          <div className="field">
            <span className="field-label">Source</span>
            <select
              className="select"
              value={source}
              disabled={sources.length === 0}
              onChange={(e) => onSourceChange(e.target.value)}
            >
              {sources.length === 0 ? (
                <option value="">Loading…</option>
              ) : (
                sources.map((s) => (
                  <option key={s.id} value={s.id}>
                    {s.label}
                  </option>
                ))
              )}
            </select>
          </div>
          <div className="field">
            {/* The SOURCE database (the one to migrate FROM). The target
                database on ClickHouse Cloud is named separately by the
                agent during step 1 — partners confirm it in chat.
                We fetch the live list of databases from the source
                connector; if the backend couldn't list (creds missing,
                connection failure), we fall back to a free-text input
                so the partner can still type a name. */}
            <span className="field-label">
              Source database
              {dbListError ? (
                <span
                  title={dbListError}
                  style={{
                    marginLeft: 6,
                    color: "var(--ch-amber)",
                    textTransform: "none",
                    fontWeight: 400,
                  }}
                >
                  (couldn't list databases, type a name)
                </span>
              ) : null}
            </span>
            {dbList === null ? (
              <select className="select" disabled>
                <option>Loading…</option>
              </select>
            ) : dbList.length > 0 ? (
              <select
                className="select"
                value={dbList.includes(database) ? database : ""}
                onChange={(e) => onDatabaseChange(e.target.value)}
              >
                {!dbList.includes(database) && (
                  <option value="">Select a database</option>
                )}
                {dbList.map((d) => (
                  <option key={d} value={d}>
                    {d}
                  </option>
                ))}
              </select>
            ) : (
              <input
                className="input"
                value={database}
                onChange={(e) => onDatabaseChange(e.target.value)}
                placeholder="database to migrate from"
              />
            )}
          </div>
          <div className="field" style={{ justifyContent: "flex-end" }}>
            <span className="field-label">
              Queries{isCustom ? " (edited)" : ""}
            </span>
            <button
              className="btn"
              onClick={() => setDialogOpen(true)}
            >
              <Icon d={ICONS.edit} /> Edit {olapCount} queries
            </button>
          </div>
        </div>
      </CollapsibleBlock>

      <CollapsibleBlock
        title="Conversation"
        collapsed={isC("conversation")}
        onToggle={() => toggleBlock("conversation")}
      >
        <div className="convo-row">
          <select
            className="select"
            value={conversationId ?? "__new__"}
            onChange={(e) =>
              onConversationChange(e.target.value === "__new__" ? null : e.target.value)
            }
          >
            <option value="__new__">New conversation</option>
            {conversationId &&
              !sourceConvos.find((c) => c.conversationId === conversationId) && (
                <option value={conversationId}>
                  (current) {conversationId.slice(0, 8)}…
                </option>
              )}
            {sourceConvos.map((c) => (
              <option key={c.conversationId} value={c.conversationId}>
                {(c.title || "Untitled").slice(0, 60)} ({fmtRelativeShort(c.updatedAt)})
              </option>
            ))}
          </select>
        </div>
      </CollapsibleBlock>

      <CollapsibleBlock
        title="Migration steps"
        collapsed={isC("steps")}
        onToggle={() => toggleBlock("steps")}
      >
        <div className="steps-grid">
          {visibleSteps.map((s, i) => {
            const busy = busyStep === s.id;
            const state =
              s.id === activeStep ? "active" : fired.includes(s.id) ? "done" : "";
            return (
              <button
                key={s.id}
                className={`step-tile ${state}`}
                aria-current={state === "active" ? "step" : undefined}
                disabled={busyStep !== null}
                onClick={() => fireStep(s.id)}
              >
                <span className="num">{busy ? "…" : i + 1}</span>
                <span className="title">{s.title}</span>
                <span className="sub">{s.short}</span>
              </button>
            );
          })}
        </div>
        {stepError && (
          <div className="step-error">
            ⚠ {stepError}
          </div>
        )}
      </CollapsibleBlock>

      <OlapQueriesDialog open={dialogOpen} onClose={() => setDialogOpen(false)} />
    </div>
  );
}

function fmtRelativeShort(iso: string): string {
  const diff = Math.max(0, Date.now() - new Date(iso).getTime()) / 1000;
  if (diff < 60) return `${Math.floor(diff)}s ago`;
  if (diff < 3600) return `${Math.floor(diff / 60)}m ago`;
  if (diff < 86400) return `${Math.floor(diff / 3600)}h ago`;
  return new Date(iso).toLocaleDateString();
}
