import type { SqliteDatabase } from "@earendil-works/chord/sqlite";
import type { Models } from "@earendil-works/pi-ai";
import {
  Harness,
  type ConversationId,
  type ConversationView,
  type EntryId,
  type EntryRecord,
  type TaskId,
  type WatchHandle,
} from "@earendil-works/pi-durable";
import type { ExecutionEnv } from "@earendil-works/pi-durable/env";
import { SqliteStorage } from "@earendil-works/pi-durable/storage/sqlite";
import { swiftCall, type SwiftOps } from "./host/swift-call";
import { conversationOps } from "./runtime/conversation-ops";
import { viewChange } from "./runtime/entries";
import { piContext as context } from "./runtime/pi-context";
import { agentChange } from "./runtime/swift-context";
import type { SwiftRegistry } from "./runtime/swift-registry";
import { documentToken, signalToken } from "./runtime/swift-state";
import type {
  JsonValue,
  SwiftConversationSettings,
  SwiftDocument,
  SwiftSettings,
  SwiftViewChange,
} from "./wire";

export type HarnessOptions = {
  database: SqliteDatabase;
  models: Models;
  registry: SwiftRegistry;
  env?: ExecutionEnv;
  settings?: SwiftSettings;
};

type StartTask = { task: string; input: JsonValue; background: boolean };

/** Pi's `Harness`, answering what the app asks it by name. */
export async function openHarness(options: HarnessOptions) {
  const { database, models, registry, env } = options;

  if (registry.isServing) {
    throw new Error("The registry already belongs to a harness");
  }

  let settings = options.settings ?? {};
  const storage = await SqliteStorage.open(database);
  const harness = await Harness.open(
    storage,
    {
      models,
      registry: registry.pi as never,
      env: () => env,
      onReport: (report) => {
        const extension = "extension" in report ? ` in ${report.extension}` : "";
        console.error(`${report.kind}${extension}:`, report.error);
      },
      settings: () => settings,
    },
    context,
  );

  registry.serve(harness);
  const { contexts } = registry;

  const watches = new Map<number, { watch: WatchHandle<unknown>; ended: Promise<unknown> }>();
  let watchCount = 0;

  /** Sends Swift the watch's value now, then after each change, then that it ended. */
  async function follow<Value>(
    watch: WatchHandle<Value>,
    handler: string,
    change: (value: Value) => unknown,
  ) {
    const send = async (event: object) =>
      swiftCall(contexts.native, handler, { event }).catch((error) => console.error(error));

    await send({ value: await change(watch.value) });
    watch.start(async (call) => {
      if (call.kind === "value") {
        await send({ value: await change(call.value) });
      }
    });

    const id = ++watchCount;
    const ended = watch.closed.then(() => {
      watches.delete(id);

      return send({});
    });

    watches.set(id, { watch, ended });

    return id;
  }

  const ops: SwiftOps = {
    ...contexts.readOps({}, context),
    ...contexts.waitOps(context),
    ...conversationOps(contexts, context),

    resume: () => harness.resume(),

    root: async () => (await harness.root(context)).id,

    hasConversation: async ({ id }: { id: ConversationId }) =>
      (await harness.conversation(id, context)) !== undefined,

    createConversation: async ({ settings }: { settings: SwiftConversationSettings }) =>
      (
        await harness.createConversation(
          { ownership: { kind: "ownerless" }, agent: agentChange(settings) },
          context,
        )
      ).id,

    inspect: async () => {
      const { tasks, submissions } = await harness.inspect(context);

      return {
        tasks: tasks.map(({ record, state }) => ({
          id: record.id,
          name: record.kind,
          conversationID: record.conversationId,
          ownerID: record.owner,
          status: state.kind,
          input: record.input,
          isBackground: record.background,
        })),
        submissions: submissions.map(({ id, conversationId, requestId, status }) => ({
          id,
          conversationID: conversationId,
          requestID: requestId,
          isQueued: status === "queued",
        })),
      };
    },

    startTask: async ({ conversation, ...start }: StartTask & { conversation: ConversationId }) => {
      const task = await harness.commit(
        (tx) => contexts.startTask(tx, start, { conversationId: conversation }),
        context,
      );

      harness.resume();

      return task;
    },

    sendSignal: (sent: { task: number; signal: string; key: string; value: JsonValue }) =>
      harness.signal(sent.task as TaskId, signalToken(sent.signal), sent.key, sent.value, context),

    commit: async (commit: { handler: string; conversation?: ConversationId }) => {
      const id = commit.conversation;
      const target = id === undefined ? undefined : await contexts.conversation(id, context);
      const origin = id === undefined ? {} : { conversationId: id };

      await harness.commit(
        (tx) => contexts.runCommit(commit.handler, tx, origin, target, context),
        context,
      );

      harness.resume();
    },

    usage: () => harness.usage(context),
    waitForIdle: () => harness.waitForIdle(context),

    setSettings: (changed: { settings: SwiftSettings }) => {
      settings = changed.settings;
    },

    watchConversation: async (watched: { conversation: ConversationId; handler: string }) => {
      const conversation = await contexts.conversation(watched.conversation, context);
      let last: EntryId | undefined;

      const between = async (from: EntryId, to: EntryId) => {
        const query = { minEntryId: from, maxEntryId: to, order: "ascending" as const };
        const found: EntryRecord[] = [];
        let page;

        do {
          page = await conversation.entries(query, 100, page?.next, context);
          found.push(...page.items);
        } while (page.next);

        return found.filter(({ id }) => id > from && id < to);
      };

      const change = async (view: ConversationView): Promise<SwiftViewChange> => {
        const changed = await viewChange(view, last, between);
        last = view.entries.at(-1)?.id ?? view.before ?? last;

        // An empty conversation has sent everything too, so what comes next is new.
        last ??= 0 as EntryId;

        return changed;
      };

      return follow(await conversation.watch(context), watched.handler, change);
    },

    watchValue: async ({
      document,
      conversation,
      handler,
    }: {
      document: SwiftDocument;
      conversation?: ConversationId;
      handler: string;
    }) => {
      const token = documentToken(document);
      const owner = contexts.owner({ document, conversation }, {}) as [ConversationId];

      // Pi only watches what exists.
      await harness.commit(async (tx) => void (await tx.doc(token, ...owner)), context);
      const watch = (await harness.watchDoc(token, ...owner, context))!;

      return follow(watch, handler, ({ value }) => value);
    },

    stopWatching: async ({ id }: { id: number }) => {
      const watching = watches.get(id);
      await watching?.watch.stop();
      await watching?.ended;
    },

    close: async () => {
      const ending = [...watches.values()];
      await Promise.all(ending.map(({ watch }) => watch.stop()));
      await Promise.all(ending.map(({ ended }) => ended));
      await harness.close(context);
      await database.close();
    },
  };

  return { ops, harness };
}
