/**
 * The JSON PiKit's JavaScript and Swift exchange. `Transcript.swift`,
 * `AgentTool.swift`, `AgentExtension.swift` and `PiAgent.swift` hold the other side, so change them together.
 */
import type { JsonValue } from "./runtime/documents";

/** A tool the app defined in Swift. `handler` and `cancel` name Swift functions, as in all of these. */
export type SwiftTool = {
  handler: string;
  /** Cleans up after a call that was stopped while it was parked. */
  cancel: string;
  name: string;
  /** What the transcript calls it. */
  label: string;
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
  sections: { name: string; handler: string }[];
  hooks: { kind: SwiftHookKind; handler: string }[];
  wraps: SwiftWrap[];
  tasks: SwiftTask[];
};

/** A value the app keeps in the agent's database. */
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

/** How every conversation runs. What is absent is PiKit's default. */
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
};

/** How a prompt ended: with an answer, or with the reason there is none. */
export type SwiftSettlement = { reason: string; answer?: string; detail?: string };

/** The tools PiKit brings. `files` is read, write, edit, ls, find, grep and delete. */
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

/** One transcript row as the app renders it. */
export type TranscriptRow =
  | {
      kind: "user";
      id: string;
      requestId: string;
      text: string;
      /** Waiting for the current run to finish. */
      queued: boolean;
      /** Set while queued, so the person can withdraw it. */
      submissionId?: number;
      time?: number;
    }
  | {
      kind: "assistant";
      id: string;
      text: string;
      /** The model's reasoning summary for this message, when it produced one. */
      reasoning?: string;
      streaming: boolean;
      time?: number;
    }
  | {
      kind: "tool";
      id: string;
      name: string;
      label: string;
      subject?: string;
      status: "queued" | "running" | "done" | "failed" | "stopped";
      output?: string;
      /** What a Swift tool returned for the transcript. */
      details?: JsonValue;
      time?: number;
    }
  | {
      kind: "error";
      id: string;
      text: string;
      /** The provider that refused the request, when one did. */
      provider?: string;
      code?: "missing_credentials";
    }
  /** An entry the app wrote itself. */
  | { kind: "entry"; id: string; entryKind: string; data?: JsonValue };

export type AgentStatus = { busy: boolean; activity?: string };

/** A change to a watched conversation's transcript. */
export type TranscriptUpdate = {
  conversationId: string;
  /** A reset replaces every row; otherwise rows upsert by id and removed ids are deleted. */
  reset: boolean;
  rows: TranscriptRow[];
  /** Where a row new to this update goes: after the named row, or first when null. */
  after: Record<string, string | null>;
  removed: string[];
  status: AgentStatus;
};
