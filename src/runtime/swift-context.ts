import type { Context } from "@earendil-works/chord/context";
import type { AssistantMessage } from "@earendil-works/pi-ai";
import {
  configure,
  type AgentChange,
  type Conversation,
  type ConversationId,
  type EntryId,
  type EntryRecord,
  type Harness,
  type HookApi,
  type RegistryReader,
  type SignalResult,
  type SubmissionId,
  type Task,
  type TaskId,
  type ToolExecutionApi,
  type Tx,
} from "@earendil-works/pi-durable";
import type { PiKitNative } from "../host/native";
import { swiftCall, type SwiftOps } from "../host/swift-call";
import type {
  Content,
  SwiftConversationSettings,
  SwiftDocument,
  SwiftOutcome,
  SwiftSelection,
  SwiftSettlement,
} from "../wire";
import {
  ConversationCatalog,
  asConversationId,
  promptEntryKind,
  type JsonValue,
  type PromptEntry,
} from "./documents";
import { piContext } from "./pi-context";
import { StartedTasks, documentToken, signalToken } from "./swift-state";

type RunnableTask = Task<JsonValue, { phase: string }, JsonValue, object>;

/** Where a call to Swift comes from. */
type Origin = { conversationId: ConversationId; taskId?: TaskId };

type DocumentPlace = { document: SwiftDocument; conversation?: string };

type StartTask = { task: string; input: JsonValue; background?: boolean };

export const messageText = (message: AssistantMessage) =>
  message.content.flatMap((part) => (part.type === "text" ? [part.text] : [])).join("\n\n");

/** PiKit's own extensions, which every conversation has: its tools and instructions, and tool search. */
export const baseExtensions: readonly string[] = ["app", "tool-search"];

const named = (names: readonly string[]) => names.map((name) => ({ name })) as never[];

// Pi stores the names of the tools and extensions it is given, and reads nothing else of them.
const selection = (value: SwiftSelection | null | undefined, base: readonly string[] = []) =>
  value === undefined || value === null
    ? value
    : value.only
      ? named([...base, ...value.only])
      : { remove: named(value.except ?? []) };

export function agentChange(settings: SwiftConversationSettings): AgentChange {
  const { model, reasoning, extensions, tools, offeredTools, instructions, maxTurns } = settings;

  return {
    ...(model ? { model } : {}),
    ...(reasoning ? { thinkingLevel: reasoning === "none" ? "off" : reasoning } : {}),
    extensions: selection(extensions, baseExtensions),
    tools: selection(tools),
    modelTools: selection(offeredTools),
    ...(instructions === undefined ? {} : { instructions: instructions || null }),
    ...(maxTurns === undefined ? {} : { maxTurns: maxTurns || null }),
    ...(settings.compaction ? { compaction: settings.compaction } : {}),
  };
}

const swiftEntry = ({ id, kind, data, model, byTaskId }: EntryRecord) => ({
  id,
  kind,
  data,
  messages: model ?? [],
  taskID: byTaskId,
});

/** An entry kind of the app's own. */
function appEntry(kind: string, data: JsonValue | undefined, text: string | undefined) {
  if (!kind || kind.startsWith("pi.") || kind.startsWith("pikit.")) {
    throw new Error(`An entry cannot be of the kind "${kind}"`);
  }

  return {
    kind,
    ...(data === undefined ? {} : { data }),
    ...(text === undefined
      ? {}
      : { model: [{ role: "user" as const, content: text, timestamp: Date.now() }] }),
  };
}

/**
 * What Swift code can ask Pi, for each place it runs in: a hook, a tool, a task, a commit, or
 * the app itself. The ops read through the Harness, whose committed state every place sees.
 */
export class SwiftContexts {
  harness!: Harness;

  constructor(
    readonly native: Pick<PiKitNative, "runHandler" | "cancelCall">,
    private readonly registry: RegistryReader,
  ) {}

  async catalog(context: Context) {
    return (await this.harness.snapshot(ConversationCatalog, context))?.conversations ?? {};
  }

  /** The app's id for a conversation, which is the only one Swift knows. */
  async appId(id: ConversationId, context: Context) {
    const found = Object.entries(await this.catalog(context)).find(
      ([, conversation]) => conversation.id === Number(id),
    );

    if (!found) {
      throw new Error(`Conversation ${id} is not one of the app's`);
    }

    return found[0];
  }

  async conversation(id: string, context: Context): Promise<Conversation> {
    const found = (await this.catalog(context))[id];

    if (!found) {
      throw new Error(`There is no conversation ${id}`);
    }

    return (await this.harness.conversation(asConversationId(found.id), context))!;
  }

  task(name: string) {
    const task = name.startsWith("pi.") ? undefined : this.registry.snapshot().task(name);

    if (!task) {
      throw new Error(`No installed extension has a task named ${name}`);
    }

    return task as unknown as RunnableTask;
  }

  /** Calls a Swift function from `origin` with the given ops. */
  async call<Reply>(
    handler: string,
    origin: Origin,
    context: Context,
    call: { event?: unknown; details?: object; ops?: SwiftOps } = {},
  ) {
    return swiftCall<Reply>(this.native, handler, {
      event: call.event,
      context: {
        conversationID: await this.appId(origin.conversationId, context),
        taskID: origin.taskId,
        ...call.details,
      },
      ops: { ...this.readOps(origin, context), ...call.ops },
      signal: context.abortSignal,
    });
  }

  // Which document an address means: the conversation or task the code runs in, unless it names another.
  async owner({ document, conversation }: DocumentPlace, origin: Partial<Origin>, tx?: Tx) {
    if (document.scope === "session") {
      return [];
    }

    if (document.scope === "task") {
      if (origin.taskId === undefined) {
        throw new Error(`${document.name} belongs to a task, and there is none here`);
      }

      return [origin.taskId];
    }

    if (conversation === undefined) {
      if (origin.conversationId === undefined) {
        throw new Error(`${document.name} belongs to a conversation. Name the conversation`);
      }

      return [origin.conversationId];
    }

    const conversations = tx
      ? (await tx.doc(ConversationCatalog)).conversations
      : await this.catalog(piContext);

    if (!conversations[conversation]) {
      throw new Error(`There is no conversation ${conversation}`);
    }

    return [asConversationId(conversations[conversation].id)];
  }

  /** Committed state: the app's documents, the conversation's entries, and its agent. */
  readOps(origin: Partial<Origin>, context: Context): SwiftOps {
    const here = async (conversation: string | undefined) => {
      if (conversation !== undefined) {
        return this.conversation(conversation, context);
      }

      return (await this.harness.conversation(origin.conversationId!, context))!;
    };

    return {
      value: async (place: DocumentPlace) =>
        (await this.harness.snapshot(
          documentToken(place.document),
          ...((await this.owner(place, origin)) as [ConversationId]),
          context,
        )) ?? null,

      entries: async (query: {
        conversation?: string;
        from?: number;
        to?: number;
        newestFirst: boolean;
        limit: number;
      }) => {
        const page = await (
          await here(query.conversation)
        ).entries(
          {
            minEntryId: query.from as EntryId | undefined,
            maxEntryId: query.to as EntryId | undefined,
            order: query.newestFirst ? "descending" : "ascending",
          },
          query.limit,
          undefined,
          context,
        );

        return page.items.map(swiftEntry);
      },

      agent: async ({ conversation }: { conversation?: string }) => {
        const agent = await (await here(conversation)).agent(context);

        return {
          model: agent.model,
          reasoning: agent.thinkingLevel === "off" ? "none" : agent.thinkingLevel,
          tools: agent.tools.map((tool) => tool.name),
          extensions: agent.extensions
            .map((extension) => extension.name)
            .filter((name) => !baseExtensions.includes(name)),
          instructions: agent.instructions,
          maxTurns: agent.maxTurns,
        };
      },
    };
  }

  /** What a task remembers: its memos and the signals sent to it. */
  taskOps(api: Pick<HookApi, "memo" | "readSignal">, context: Context): SwiftOps {
    return {
      memo: async ({ name, value }: { name: string; value?: JsonValue }) =>
        (value === undefined
          ? await api.memo<JsonValue>(name, context)
          : await api.memo<JsonValue>(name, value, context)) ?? null,

      signal: async ({ signal, key }: { signal: string; key: string }) =>
        (await api.readSignal(signalToken(signal), key, context)) ?? null,
    };
  }

  /** What only running work can do: commit, start tasks, and drive conversations of its own. */
  workOps(
    origin: Required<Origin>,
    commit: (change: (tx: Tx) => Promise<void>) => Promise<void>,
    context: Context,
    /** The work never runs again after a restart, so neither do the tasks it started. */
    abandonOnRestart = false,
  ): SwiftOps {
    return {
      commit: async ({ handler }: { handler: string }) => {
        const conversation = await this.harness.conversation(origin.conversationId, context);
        await commit((tx) => this.runCommit(handler, tx, origin, conversation, context));
      },

      startTask: async ({ key, ...start }: StartTask & { key: string }) => {
        let id: number | undefined;

        await commit(async (tx) => {
          const started = await tx.doc(StartedTasks, origin.taskId);
          id = started.tasks[key];

          if (id === undefined) {
            id = Number(await this.startTask(tx, start, origin, abandonOnRestart));
            started.tasks[key] = id;
          }
        });

        return id;
      },

      ...this.waitOps(context),

      openConversation: async ({
        name,
        settings,
      }: {
        name: string;
        settings: SwiftConversationSettings;
      }) => {
        const parent = await this.appId(origin.conversationId, context);
        const id = `${parent}/${origin.taskId}/${name}`;

        await commit(async (tx) => {
          const { conversations } = await tx.doc(ConversationCatalog);

          if (conversations[id]) {
            return;
          }

          const created = await tx.createConversation({
            ownership: { kind: "task", taskId: origin.taskId },
          });

          conversations[id] = { id: Number(created.id), archived: false, parent };
          await configure(tx, created.id, agentChange(settings));
        });

        return id;
      },

      ask: async (question: {
        conversation: string;
        requestID: string;
        text: string;
        content: Content[];
        steers: boolean;
      }) => {
        const conversation = await this.conversation(question.conversation, context);
        const entry: PromptEntry = { requestId: question.requestID, text: question.text };
        const submission = await conversation.submit(
          {
            type: "input",
            requestId: question.requestID,
            content: question.content,
            whenBusy: question.steers ? "steer" : "followUp",
            entry: { kind: promptEntryKind, data: entry },
          },
          context,
        );

        return this.settlement(submission.id, context);
      },

      stopConversation: async ({ conversation }: { conversation: string }) => {
        await (await this.conversation(conversation, context)).abort(context);
      },
    };
  }

  waitOps(context: Context): SwiftOps {
    return {
      taskOutcome: async ({ id }: { id: number }): Promise<SwiftOutcome> => {
        const { outcome } = (await this.harness.waitForTask(id as TaskId<JsonValue>, context))
          .state;

        switch (outcome.status) {
          case "completed":
            return { status: "completed", output: outcome.result ?? null };
          case "failed":
          case "faulted":
            return { status: "failed", message: outcome.error.message };
          case "aborted":
            return { status: "stopped" };
          case "orphaned":
            return { status: "failed", message: `The task cannot run: ${outcome.reason}` };
        }
      },

      stopTask: async ({ id }: { id: number }) => {
        await this.harness.abortTask(id as TaskId, context);
      },
    };
  }

  /** What a running tool adds: progress, and calls of other tools. */
  toolOps(api: ToolExecutionApi, context: Context): SwiftOps {
    type Call = { name: string; arguments: never; key?: string };

    return {
      ...this.taskOps(api, context),
      output: ({ text }: { text: string }) => api.output(text),
      details: ({ value }: { value: JsonValue }) => api.details({ swift: value }, context),
      remark: (remark: { severity: "info" | "warn" | "error"; message: string }) =>
        api.diagnostic(remark),

      callTool: async (call: Call) => {
        const result = await api.executeTool(
          call.name,
          call.arguments,
          context,
          call.key === undefined ? {} : { key: call.key },
        );

        const details = result.details as { swift?: JsonValue } | undefined;

        return {
          taskID: result.taskId,
          isError: result.isError,
          value: result.structuredOutput,
          details: details?.swift,
          remarks: result.diagnostics.map(({ message }) => message),
        };
      },
    };
  }

  startTask(
    tx: Tx,
    { task, input, background = false }: StartTask,
    origin: Partial<Origin>,
    abandonOnRestart = false,
  ) {
    if (origin.conversationId === undefined) {
      throw new Error("A task belongs to a conversation. Name the conversation");
    }

    return tx.createTask(
      this.task(task),
      input,
      origin.taskId === undefined || background
        ? {
            ownership: { kind: "conversation" },
            conversationId: origin.conversationId,
            background,
          }
        : { ownership: { kind: "task", taskId: origin.taskId }, abandonOnRestart },
    );
  }

  /** Runs a Swift commit. Everything it asks goes to `tx`, and is stored together or not at all. */
  async runCommit(
    handler: string,
    tx: Tx,
    origin: Partial<Origin>,
    conversation: Pick<Conversation, "admit"> | undefined,
    context: Context,
  ) {
    const target = () => {
      if (origin.conversationId === undefined) {
        throw new Error("This commit has no conversation. Name the conversation");
      }

      return origin.conversationId;
    };

    const draft = async (place: DocumentPlace) =>
      tx.doc(
        documentToken(place.document),
        ...((await this.owner(place, origin, tx)) as [ConversationId]),
      );

    await swiftCall(this.native, handler, {
      signal: context.abortSignal,
      ops: {
        // A copy: the draft ends with the commit.
        value: async (place: DocumentPlace) => ({
          value: structuredClone((await draft(place)).value),
        }),
        setValue: async ({ value, ...place }: DocumentPlace & { value: JsonValue }) => {
          (await draft(place)).value = value;
        },
        removeValue: async (place: DocumentPlace) =>
          tx.retireDoc(
            documentToken(place.document),
            ...((await this.owner(place, origin, tx)) as [ConversationId]),
          ),
        append: async (entry: { kind: string; data?: JsonValue }) =>
          (await tx.appendEntry(target(), appEntry(entry.kind, entry.data, undefined))).id,
        startTask: (start: StartTask) => this.startTask(tx, start, origin),
        sendSignal: (sent: {
          task: number;
          signal: string;
          key: string;
          value: JsonValue;
        }): Promise<SignalResult> =>
          tx.signal(sent.task as TaskId, signalToken(sent.signal), sent.key, sent.value),
        submit: ({ requestID, text, content, steers }: SubmitInCommit) => {
          target();
          const entry: PromptEntry = { requestId: requestID, text };

          return conversation!.admit(tx, {
            type: "input",
            requestId: requestID,
            content,
            whenBusy: steers ? "steer" : "followUp",
            entry: { kind: promptEntryKind, data: entry },
          });
        },
      },
    });
  }

  /** Waits for a prompt to be answered, or to end without an answer. */
  async settlement(id: SubmissionId, context: Context): Promise<SwiftSettlement> {
    const submission = await this.harness.submission(id, context);

    if (!submission) {
      throw new Error(`There is no submission ${id}`);
    }

    const record = await submission.wait(context);

    if (record.status === "unanswered") {
      return {
        reason: record.reason,
        ...(typeof record.detail === "string" ? { detail: record.detail } : {}),
      };
    }

    const conversation = await this.harness.conversation(record.conversationId, context);

    return {
      reason: "answer",
      answer: await this.answerText(conversation!, record.answer, context),
    };
  }

  async answerText(conversation: Conversation, entryId: EntryId | undefined, context: Context) {
    if (entryId === undefined) {
      return undefined;
    }

    const query = { minEntryId: entryId, maxEntryId: entryId };
    const [entry] = (await conversation.entries(query, 1, undefined, context)).items;
    const message = entry?.model?.[0];

    return message?.role === "assistant" ? messageText(message) : undefined;
  }

  /** Appends an entry of the app's own. With `text`, the model reads it as a message. */
  async write(
    conversation: Conversation,
    entry: { kind: string; data?: JsonValue; text?: string },
    context: Context,
  ) {
    await conversation.submit(
      { type: "write", entry: appEntry(entry.kind, entry.data, entry.text) },
      context,
    );
  }
}

type SubmitInCommit = { requestID: string; text: string; content: Content[]; steers: boolean };
