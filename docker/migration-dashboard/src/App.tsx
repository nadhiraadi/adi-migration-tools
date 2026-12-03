import { useEffect, useRef, useState } from "react";
import { Chrome } from "./components/Chrome";
import { SetupRail } from "./components/SetupRail";
import { LiveRun } from "./components/LiveRun";
import { ChatWrap } from "./components/ChatWrap";
import { OlapQueriesProvider } from "./context/OlapQueriesContext";
import { api, type Run } from "./lib/api";
import { presetNewChatAgent } from "./lib/librechat";
import { useLiveRun, type DisplayStatus } from "./hooks/useLiveRun";
import type { SourceMeta } from "./types";

const LAST_CONV_KEY = "mk:lastConversationId";
const LAST_SOURCE_KEY = "mk:lastSource";

interface CollapseState {
  hero: boolean;
  setup: boolean;
  conversation: boolean;
  steps: boolean;
}

export function App() {
  // ─── Sources (from backend) ────────────────────────────────
  const [sources, setSources] = useState<SourceMeta[] | null>(null);
  const [source, setSource] = useState<string>("");
  const [database, setDatabase] = useState<string>("");

  useEffect(() => {
    let cancelled = false;
    api
      .listSources()
      .then((list) => {
        if (cancelled) return;
        setSources(list);
        if (list.length > 0) {
          // Restore the last source and open its conversation the same way
          // a source switch does, so a reload never shows a stale/deleted
          // conversation or another source's chat.
          let saved: string | null = null;
          try {
            saved = window.localStorage.getItem(LAST_SOURCE_KEY);
          } catch {
            /* storage unavailable */
          }
          handleSourceChange((list.find((s) => s.id === saved) ?? list[0]).id, list);
        }
      })
      .catch(() => {
        if (!cancelled) setSources([]);
      });
    return () => {
      cancelled = true;
    };
  }, []);

  const handleSourceChange = (next: string, list = sources) => {
    setSource(next);
    try {
      window.localStorage.setItem(LAST_SOURCE_KEY, next);
    } catch {
      /* storage unavailable */
    }
    const meta = list?.find((s) => s.id === next);
    if (meta) setDatabase(meta.default_database);
    // Switching sources means switching agents. Ask the backend for
    // a conversation already bound to the new source's agent (reused
    // if recent, otherwise created fresh). The iframe navigates to
    // that conversation, and LibreChat presents the right agent in
    // the new-chat UI because the conversation document carries the
    // matching `agent_id`.
    //
    // URL params on `/c/new` are NOT honored by LibreChat v0.8.5 —
    // only `redirect_uri` is read. The pre-created-conversation path
    // is the reliable mechanism.
    (async () => {
      try {
        const r = await api.conversationForSource(next);
        if (r.conversation_id) {
          setSelectedConvId(r.conversation_id);
          window.localStorage.setItem(LAST_CONV_KEY, r.conversation_id);
        } else {
          openNewChat(r.agent_id);
        }
      } catch (e) {
        // If the backend can't bind a conversation (Mongo down, agent
        // missing), fall back to a fresh /c/new — partner picks the
        // agent manually. Don't block the source switch on this.
        console.warn("conversationForSource failed:", e);
        setSelectedConvId(null);
        window.localStorage.removeItem(LAST_CONV_KEY);
      }
    })();
  };

  // ─── Conversation (persists across refresh) ────────────────
  const [selectedConvId, setSelectedConvId] = useState<string | null>(() => {
    if (typeof window === "undefined") return null;
    return window.localStorage.getItem(LAST_CONV_KEY);
  });
  const iframeRef = useRef<HTMLIFrameElement>(null);

  // Sync state ← iframe URL. When LibreChat creates a conversation after
  // the first message (path flips /c/new → /c/<uuid>) we capture the
  // new id so the picker reflects it and refresh resumes it.
  useEffect(() => {
    const id = window.setInterval(() => {
      const w = iframeRef.current?.contentWindow;
      if (!w) return;
      let path: string;
      try {
        path = w.location.pathname;
      } catch {
        return;
      }
      const m = path.match(/^\/c\/([^/?#]+)$/);
      if (!m) return;
      const id2 = m[1];
      if (id2 === "new") {
        if (selectedConvId !== null) {
          setSelectedConvId(null);
          window.localStorage.removeItem(LAST_CONV_KEY);
        }
        return;
      }
      if (id2 !== selectedConvId) {
        setSelectedConvId(id2);
        window.localStorage.setItem(LAST_CONV_KEY, id2);
      }
    }, 2000);
    return () => window.clearInterval(id);
  }, [selectedConvId]);

  // Fresh chat on the given agent: LibreChat's /c/new (instant, no
  // spinner) with the agent pre-selected. The nonce forces the iframe to
  // reload even when it is already on /c/new for another agent.
  const [chatNonce, setChatNonce] = useState(0);
  const openNewChat = (agentId: string | null | undefined) => {
    if (agentId) presetNewChatAgent(agentId);
    setSelectedConvId(null);
    window.localStorage.removeItem(LAST_CONV_KEY);
    setChatNonce((n) => n + 1);
  };

  const handleConversationChange = (next: string | null) => {
    if (next === null) {
      const agentId = sources?.find((s) => s.id === source)?.agent_id;
      if (agentId) {
        openNewChat(agentId);
      } else {
        // agent id unknown at page load — ask the backend for it
        api
          .conversationForSource(source)
          .then((r) => openNewChat(r.agent_id))
          .catch(() => openNewChat(null));
      }
      return;
    }
    setSelectedConvId(next);
    window.localStorage.setItem(LAST_CONV_KEY, next);
  };

  // ─── Runs (list polled every 2 s) ──────────────────────────
  const [runs, setRuns] = useState<Run[]>([]);
  const [selectedRunId, setSelectedRunId] = useState<string | null>(null);
  // Newest run id seen per source: when step 2 starts a new run, the KPI
  // panel follows it even if an older run is still selected.
  const newestSeenRef = useRef<Record<string, string | undefined>>({});

  useEffect(() => {
    let cancelled = false;
    const tick = async () => {
      try {
        const list = await api.listRuns();
        if (cancelled) return;
        // Only the selected source's runs: the KPI panel must not show
        // an Oracle run while BigQuery is selected. Source ids use `-`,
        // migrationkit source_type uses `_` (clickhouse-oss / clickhouse_oss).
        const mine = list.filter(
          (r) => r.source_type.replace(/_/g, "-") === source,
        );
        setRuns(mine);
        // Auto-select the newest run when nothing is selected yet, when
        // the selected run was deleted / belongs to another source, or
        // when a new run has just started for this source.
        const newest = mine[0]?.run_id;
        const seen = newestSeenRef.current[source];
        newestSeenRef.current[source] = newest;
        const isNewRun = seen !== undefined && newest !== undefined && newest !== seen;
        if (
          isNewRun ||
          !selectedRunId ||
          !mine.some((r) => r.run_id === selectedRunId)
        ) {
          setSelectedRunId(newest ?? null);
        }
      } catch {
        /* swallow — the LiveRun hook will show its own error */
      }
    };
    tick();
    const id = window.setInterval(tick, 2000);
    return () => {
      cancelled = true;
      window.clearInterval(id);
    };
  }, [selectedRunId, source]);

  // Chrome status pill follows the displayed run's status.
  const liveForChrome = useLiveRun(selectedRunId);
  const displayedStatus: DisplayStatus = selectedRunId ? liveForChrome.status : "idle";

  // ─── Collapse state (independent per block) ────────────────
  const [collapsed, setCollapsed] = useState<CollapseState>({
    hero: false,
    setup: false,
    conversation: false,
    steps: false,
  });
  const toggleBlock = (key: keyof CollapseState) =>
    setCollapsed((prev) => ({ ...prev, [key]: !prev[key] }));

  return (
    <OlapQueriesProvider source={source}>
      <Chrome status={displayedStatus} />
      <div className="split">
        <div className="left-rail">
          <SetupRail
            sources={sources ?? []}
            source={source}
            database={database}
            onSourceChange={handleSourceChange}
            onDatabaseChange={setDatabase}
            conversationId={selectedConvId}
            onConversationChange={handleConversationChange}
            iframeRef={iframeRef}
            runStatus={displayedStatus}
            collapsedBlocks={{
              setup: collapsed.setup,
              conversation: collapsed.conversation,
              steps: collapsed.steps,
            }}
            toggleBlock={(k) => toggleBlock(k)}
          />
          <LiveRun
            runs={runs}
            selectedRunId={selectedRunId}
            onSelectRun={setSelectedRunId}
            collapsed={collapsed.hero}
            onToggleCollapsed={() => toggleBlock("hero")}
          />
        </div>
        <div className="right-pane">
          <ChatWrap
            iframeRef={iframeRef}
            conversationId={selectedConvId}
            chatNonce={chatNonce}
            title={sources?.find((s) => s.id === source)?.agent_name}
          />
        </div>
      </div>
    </OlapQueriesProvider>
  );
}
