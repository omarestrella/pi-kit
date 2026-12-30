/**
 * The JSON PiKit's JavaScript and Swift exchange. The Swift types with these names, less the
 * `Swift` in front, hold the other side, so change them together.
 */
import type { JsonObject } from "@earendil-works/pi-durable";

export type JsonValue = JsonObject[string];

/** A tool the app defined in Swift. `handler` and `cancel` name Swift functions, as in all of these. */
export type SwiftTool = {
  handler: string;
  /** Cleans up after a call that was stopped while it was parked. */
  cancel: string;
  name: string;
  description: string;
  /** The arguments as JSON Schema. */
  parameters: Record<string, unknown>;
  /** Whether the tool runs again when the app quit during a call. */
  rerunsAfterRestart: boolean;
  /** Whether the other tools of the round wait for it. */
  runsAlone: boolean;
  callers: ("model" | "tools")[];
  /** Not offered to the model until a tool search finds it. */
  isDeferred: boolean;
  outputLimits?: { maxBytes?: number; maxLines?: number; retain?: "head" | "tail" };
  /** The schema of `structured`, for tools that call this one. */
  resultSchema?: Record<string, unknown>;
};

export type Content =
  | { type: "text"; text: string }
  | { type: "image"; data: string; mimeType: string };

type SignalKey = { signal: string; key: string };

/** Until a time in milliseconds since 1970, a signal, or whichever comes first. */
export type SwiftSleep = { until?: number; signals?: SignalKey[] };

export type SwiftPark =
  | ({ kind: "sleep"; checkpoint?: JsonValue } & SwiftSleep)
  | { kind: "wait"; on: number[]; policy: JoinPolicy; checkpoint?: JsonValue };

type JoinPolicy = "failFast" | "allSettled" | "any";

export type SwiftToolResult = {
  content: Content[];
  isError: boolean;
  /** For the transcript; the model never sees it. */
  details?: JsonValue;
  /** Ends the run without asking the model again. */
  endsRun: boolean;
  structured?: JsonValue;
  /** Continues the run in a new context that starts with this text. */
  handoff?: string;
  loadsTools?: string[];
  /** Set when the call waits instead of having a result. */
  park?: SwiftPark;
};

export type SwiftHookKind =
  | "beforeTool"
  | "afterTool"
  | "beforeRequest"
  | "beforeProviderRequest"
  | "afterResponse"
  | "onYield"
  | "afterTools"
  | "afterRun"
  | "onRunEnd"
  | "beforeCompact";

/** `target` is a tool's name or a prompt section's. */
export type SwiftWrap = { kind: "tool" | "section"; target: string; handler: string };

/** A durable task the app defined in Swift. */
export type SwiftTask = { name: string; handler: string; stopped: string };

export type SwiftTaskRequest = { task: string; input: JsonValue };

/** What one step of a task led to. */
export type SwiftTaskProgress =
  | { kind: "next"; step: JsonValue }
  | ({ kind: "sleep"; step: JsonValue } & SwiftSleep)
  | { kind: "wait"; step: JsonValue; on: number[]; policy: JoinPolicy }
  | { kind: "done"; output?: JsonValue }
  | { kind: "failed"; message: string };

export type SwiftOutcome =
  | { status: "completed"; output: JsonValue }
  | { status: "failed"; message: string }
  | { status: "stopped" };

/** An extension the app defined in Swift. */
export type SwiftExtension = {
  name: string;
  tools: SwiftTool[];
  sections: { name: string; handler: string; isTagged: boolean }[];
  hooks: { kind: SwiftHookKind; handler: string }[];
  wraps: SwiftWrap[];
  tasks: SwiftTask[];
};

/** An extension PiKit brings. */
export type PiKitExtension = { builtIn: "files" | "patch" | "tool-search" };

/** A value the app keeps in the harness's database. */
export type SwiftDocument = {
  name: string;
  scope: "session" | "conversation" | "task";
  initial: JsonValue;
  copiedToForks: boolean;
};

export type SwiftSelection = { only?: string[]; except?: string[] };

type SwiftCompaction = {
  enabled?: boolean;
  reserveTokens?: number;
  keepRecentTokens?: number;
  backgroundTokens?: number;
};

/** What to change about one conversation. A selection of null means all; what is absent stays. */
export type SwiftConversationSettings = {
  model?: { provider: string; modelId: string };
  reasoning?: "none" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max";
  extensions?: SwiftSelection | null;
  tools?: SwiftSelection | null;
  offeredTools?: SwiftSelection | null;
  /** Empty removes them. */
  instructions?: string;
  /** 0 removes the limit. */
  maxTurns?: number;
  compaction?: SwiftCompaction;
};

/** How every conversation of a harness runs. What is absent is Pi's default. */
export type SwiftSettings = {
  retry?: {
    enabled?: boolean;
    maxRetries?: number;
    baseDelayMs?: number;
    maxAgentDelayMs?: number;
  };
  compaction?: SwiftCompaction;
  stream?: {
    timeoutMs?: number;
    headers?: Record<string, string>;
    cacheRetention?: "none" | "short" | "long";
  };
  toolExecution?: "parallel" | "sequential";
  steeringMode?: "all" | "one-at-a-time";
  followUpMode?: "all" | "one-at-a-time";
  afterFailedRun?: "keep" | "continue" | "withdraw";
  restartLimit?: number;
  progress?: { partialIntervalMs?: number; outputIntervalMs?: number; persistWithinMs?: number };
  contextRetentionMs?: number;
  documentRetentionMs?: number;
};

/** Something handed to a conversation. */
export type SwiftSubmission = { requestID?: string } & (
  | {
      type: "input";
      content: Content[];
      whenBusy: "followUp" | "steer" | "reject";
      whenIdle?: "reject";
      onAbort?: "keep";
      /** What the prompt is in the history, instead of `pi.user`. */
      entry?: { kind: string; data?: JsonValue };
    }
  /** An entry of the app's own. With `text`, the model reads it as a message. */
  | { type: "write"; kind: string; data?: JsonValue; text?: string }
  | { type: "continue" }
);

/** One committed entry. The data of images is left out, since it is large and rarely needed. */
export type SwiftEntry = {
  id: number;
  kind: string;
  data?: unknown;
  messages: unknown[];
  taskID?: number;
};

/** What changed in a watched conversation. */
export type SwiftViewChange = {
  /** The entries that are new since the last change, oldest first. */
  entries: SwiftEntry[];
  /** With the first change: the entry before its first one, when there is one. */
  before?: number;
  live: unknown;
  inbox: unknown[];
};

/** How a prompt ended: with an answer, or with the reason there is none. */
export type SwiftSettlement = { reason: string; answer?: string; detail?: string };

/** The request format a provider the app describes understands. */
export type ProviderApi = "openai-responses" | "openai-completions" | "anthropic-messages";

/** A model provider the app describes. */
export type SwiftCustomProvider = {
  id: string;
  builtIn: false;
  name: string;
  baseUrl: string;
  api: ProviderApi;
  /** Whether it needs an API key or sign-in. A server on the local network may not. */
  needsCredential: boolean;
  headers?: Record<string, string>;
};

/** Where models come from: a provider Pi knows, by its id, or one the app describes. */
export type SwiftProvider = { id: string; builtIn: true } | SwiftCustomProvider;

/** A model of a provider the app describes. */
export type SwiftModel = {
  id: string;
  name: string;
  /** The levels it accepts, from `none` up to `max`. */
  reasoning: string[];
  images: boolean;
  contextWindow: number;
  maxTokens: number;
  /** US dollars for a million tokens. */
  cost?: { input: number; output: number; cacheRead: number; cacheWrite: number };
  /** pi-ai's `compat` for the provider's API. */
  compat?: { [key: string]: JsonValue };
};
