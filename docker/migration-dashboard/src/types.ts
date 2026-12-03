/** A single LibreChat conversation, surfaced in the dropdown so the
 *  partner can resume past chats instead of starting from scratch on
 *  every refresh. */
export interface Conversation {
  conversationId: string;
  title: string;
  agent_id?: string;
  endpoint?: string;
  createdAt: string;
  updatedAt: string;
}

/** A migration source as discovered by the backend at `/api/mk/sources`.
 *  The list is derived from `/sources/<id>/manifest.json` (with sensible
 *  defaults if the manifest is missing), so adding a source on disk
 *  shows up in the UI without rebuilding the dashboard. */
export interface SourceMeta {
  id: string;
  label: string;
  default_database: string;
  agent_name: string;
  /** LibreChat agent_id resolved from MongoDB at /api/sources time.
   *  When set, the dashboard navigates the chat iframe to
   *  `/c/new?endpoint=agents&agent_id=<id>` so the matching agent is
   *  pre-selected automatically when the partner picks this source. */
  agent_id?: string | null;
}

export type StepId =
  | "discover-and-design"
  | "migrate-data"
  | "validate"
  | "rewrite-queries"
  | "benchmark"
  | "optimize"
  | "convert-procedures";

export interface StepMeta {
  id: StepId;
  /** Shown only when the source ships a prompt for it. */
  optional?: boolean;
  title: string;
  short: string;
}

export const STEPS: StepMeta[] = [
  {
    id: "discover-and-design",
    title: "Discover & Design Schema",
    short: "Read the source schema and create the ClickHouse tables",
  },
  {
    id: "migrate-data",
    title: "Migrate Data",
    short: "Copy the data and follow the progress below",
  },
  {
    id: "validate",
    title: "Validate",
    short: "Compare row counts in source and target",
  },
  {
    id: "convert-procedures",
    title: "Convert Procedures",
    short: "Turn stored procedures into ClickHouse pipelines",
    optional: true,
  },
  {
    id: "rewrite-queries",
    title: "Rewrite Queries",
    short: "Translate the analytical queries to ClickHouse SQL",
  },
  {
    id: "benchmark",
    title: "Benchmark",
    short: "Time each query on both databases",
  },
  {
    id: "optimize",
    title: "Optimize",
    short: "Tune slow queries and wrap up with a summary",
  },
];
