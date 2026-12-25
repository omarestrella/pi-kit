import type { AgentStatus, TranscriptRow } from "../wire";
import { promptEntryKind, type PromptEntry } from "./documents";

type Json = any;

/** The parts of Pi's conversation view a transcript is projected from. */
export type TranscriptSource = {
  entries: readonly { id: number; kind: string; data?: Json; model?: readonly Json[] }[];
  docs: Readonly<Record<string, Json>>;
};

/** Rows travel to the device on every change, so long reasoning is trimmed. */
const reasoningLimit = 8000;

/** What the transcript calls the built-in tools. The app's own bring their labels. */
export const builtInToolLabels: Readonly<Record<string, string>> = {
  read: "Read file",
  ls: "List files",
  find: "Find files",
  grep: "Search files",
  write: "Write file",
  edit: "Edit file",
  delete: "Delete file",
  tool_search: "Find tools",
};

/** Tool labels by tool name. */
export type ToolLabels = Readonly<Record<string, string>>;

/** The argument that names what a call works on, for its row's subtitle. */
function toolSubject(args: Json): string | undefined {
  const value = args?.path ?? args?.pattern ?? args?.query ?? args?.url;

  return typeof value === "string" ? value.slice(0, 160) : undefined;
}

/** Visible reasoning; redacted blocks only carry an opaque payload for the provider. */
function messageReasoning(message: Json): string {
  return (Array.isArray(message?.content) ? message.content : [])
    .filter((part: Json) => part?.type === "thinking" && !part.redacted)
    .map((part: Json) => String(part.thinking ?? "").trim())
    .filter(Boolean)
    .join("\n\n")
    .slice(0, reasoningLimit);
}

function messageText(message: Json): string {
  const content = message?.content;

  if (typeof content === "string") {
    return content;
  }

  return (Array.isArray(content) ? content : [])
    .filter((part: Json) => part?.type === "text")
    .map((part: Json) => part.text)
    .join("\n\n");
}

/** Pi ends a result with its diagnostics, tagged for the model. People read the errors without the tags. */
function toolOutput(message: Json, diagnostics: Json[]): string {
  if (!diagnostics.length || !Array.isArray(message.content)) {
    return messageText(message);
  }

  const errors = diagnostics.filter((diagnostic) => diagnostic.severity === "error");

  return [
    messageText({ content: message.content.slice(0, -1) }),
    ...errors.map((diagnostic) => diagnostic.message),
  ]
    .filter(Boolean)
    .join("\n");
}

function toolCalls(message: Json): Json[] {
  return message?.role === "assistant" && Array.isArray(message.content)
    ? message.content.filter((part: Json) => part?.type === "toolCall")
    : [];
}

function activity(live: Json, label: (name: string) => string) {
  if (!live?.run) {
    return "Queued";
  }

  const running = (live.tools ?? []).find((tool: Json) =>
    ["running", "sleeping", "waiting"].includes(tool.status),
  );

  if (running) {
    return label(running.name);
  }

  const generation = live.generation ?? {};

  if (generation.retry) {
    return "Retrying";
  }

  if (generation.deferred) {
    return "Waiting for response";
  }

  const last = Array.isArray(generation.message?.content)
    ? generation.message.content.at(-1)
    : undefined;

  switch (last?.type) {
    case "thinking":
      return "Thinking";
    case "text":
      return "Responding";
    case "toolCall":
      return "Preparing tools";
    default:
      return "Working";
  }
}

/** Pi's committed conversation as typed rows. */
export function transcriptRows(
  source: TranscriptSource,
  labels: ToolLabels = builtInToolLabels,
): { rows: TranscriptRow[]; status: AgentStatus } {
  const label = (name: string) => labels[name] ?? name;
  const rows: TranscriptRow[] = [];
  const index = new Map<string, number>();
  const live = source.docs["pi.live"] ?? {};
  const liveCalls = new Set<string>((live.tools ?? []).map((tool: Json) => tool.callId));
  const args = new Map<string, Json>();

  const upsert = (row: TranscriptRow) => {
    const at = index.get(row.id);

    if (at === undefined) {
      index.set(row.id, rows.length);
      rows.push(row);
    } else {
      rows[at] = row;
    }
  };

  const tool = (
    callId: string,
    name: string,
    status: Extract<TranscriptRow, { kind: "tool" }>["status"],
    extra: { output?: string; details?: Json; time?: number } = {},
  ) => {
    const subject = toolSubject(args.get(callId));

    upsert({
      kind: "tool",
      id: `tool:${callId}`,
      name,
      label: label(name),
      ...(subject ? { subject } : {}),
      status,
      ...(extra.output ? { output: extra.output.slice(0, 600) } : {}),
      ...(extra.details === undefined ? {} : { details: extra.details }),
      ...(extra.time === undefined ? {} : { time: extra.time }),
    });
  };

  const assistant = (message: Json, id: string, streaming: boolean) => {
    for (const call of toolCalls(message)) {
      args.set(call.id, call.arguments);
    }

    const text = messageText(message);
    const reasoning = messageReasoning(message);

    if (text || reasoning) {
      upsert({
        kind: "assistant",
        id,
        text,
        ...(reasoning ? { reasoning } : {}),
        streaming,
        time: message.timestamp,
      });
    }

    for (const call of toolCalls(message)) {
      if (!index.has(`tool:${call.id}`)) {
        tool(call.id, call.name, liveCalls.has(call.id) || streaming ? "queued" : "stopped");
      }
    }
  };

  const toolResult = (message: Json, diagnostics: Json[]) => {
    const failed = message.isError === true;

    tool(message.toolCallId, message.toolName ?? "tool", failed ? "failed" : "done", {
      output: toolOutput(message, diagnostics),
      details: message.details?.swift,
      time: message.timestamp,
    });
  };

  const entries = [...source.entries].sort((a, b) => a.id - b.id);
  const answers = entries.flatMap((entry) => (entry.model ?? []) as Json[]);

  if (live.generation?.message) {
    answers.push(live.generation.message);
  }

  /** A failed answer that Pi asked for again. The new one replaces it, for the model too. */
  const isReplaced = (message: Json) =>
    ["error", "aborted"].includes(message.stopReason) &&
    answers[answers.indexOf(message) + 1]?.role === "assistant";

  for (const entry of entries) {
    if (entry.kind === promptEntryKind) {
      const input = entry.data as PromptEntry;

      upsert({
        kind: "user",
        id: `request:${input.requestId}`,
        requestId: input.requestId,
        text: input.text,
        queued: false,
        time: entry.model?.[0]?.timestamp,
      });

      continue;
    }

    if (!entry.kind.startsWith("pi.")) {
      upsert({
        kind: "entry",
        id: `entry:${entry.id}`,
        entryKind: entry.kind,
        ...(entry.data === undefined ? {} : { data: entry.data }),
      });

      continue;
    }

    for (const [position, message] of (entry.model ?? []).entries()) {
      if (message?.role === "assistant" && !isReplaced(message)) {
        assistant(message, `entry:${entry.id}:${position}`, false);
      } else if (message?.role === "toolResult") {
        toolResult(message, entry.data?.diagnostics ?? []);
      }
    }
  }

  const busy = !!live.run || (source.docs["pi.inbox"]?.items?.length ?? 0) > 0;
  const lastMessage = source.entries.at(-1)?.model?.at(-1);

  if (!busy && lastMessage?.role === "assistant" && lastMessage.stopReason === "error") {
    const { provider, errorMessage } = lastMessage;

    upsert({
      kind: "error",
      id: `error:${source.entries.at(-1)!.id}`,
      text: errorMessage ?? "The agent could not finish responding.",
      ...(provider ? { provider } : {}),
      // pi-ai's answer when the credential is gone, such as a sign-in that ended.
      ...(errorMessage?.includes(`Provider is not configured: ${provider}`)
        ? { code: "missing_credentials" as const }
        : {}),
    });
  } else if (!busy && live.runFailure && !["aborted", "reset"].includes(live.runFailure.reason)) {
    // A run can also end without a failed message, for example when the app closed during a request.
    upsert({
      kind: "error",
      id: `error:${source.entries.at(-1)?.id ?? "run"}`,
      text:
        live.runFailure.reason === "interrupted" || live.runFailure.reason === "restart_limit"
          ? "The app closed before the agent could finish. Send a message to continue."
          : (live.runFailure.detail ?? "The agent could not finish responding."),
    });
  }

  if (live.generation?.message) {
    assistant(live.generation.message, "partial", true);
  }

  for (const slot of live.tools ?? []) {
    const committed = rows[index.get(`tool:${slot.callId}`) ?? -1];

    if (
      committed &&
      committed.kind === "tool" &&
      !["queued", "stopped"].includes(committed.status)
    ) {
      continue;
    }

    const status =
      slot.status === "pending" ? "queued" : slot.status === "done" ? "stopped" : "running";

    tool(slot.callId, slot.name, status, { output: slot.output, details: slot.details?.swift });
  }

  for (const item of source.docs["pi.inbox"]?.items ?? []) {
    const input = item.entry?.data;

    if (item.entry?.kind === promptEntryKind && input?.requestId) {
      upsert({
        kind: "user",
        id: `request:${input.requestId}`,
        requestId: input.requestId,
        text: input.text,
        queued: true,
        submissionId: item.id,
      });
    }
  }

  return {
    rows,
    status: busy ? { busy, activity: activity(live, label) } : { busy },
  };
}
