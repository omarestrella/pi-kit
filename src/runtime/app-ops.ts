import {
  UsageDoc,
  configure,
  type CompactionResult,
  type ConversationId,
  type EntryId,
  type SubmissionId,
  type TaskId,
  type WatchHandle,
} from "@earendil-works/pi-durable";
import { swiftCall, type SwiftOps } from "../host/swift-call";
import type { SwiftConversationSettings, SwiftDocument } from "../wire";
import type { Conversations } from "./conversations";
import { ConversationCatalog, type JsonValue } from "./documents";
import { piContext } from "./pi-context";
import { agentChange, type SwiftContexts } from "./swift-context";
import { documentToken, signalToken } from "./swift-state";

type InConversation = { conversation: string };

/** What the app can ask Pi at any time, outside of any run. */
export function appOps(contexts: SwiftContexts, conversations: Conversations) {
  const context = piContext;
  const watches = new Map<number, WatchHandle<{ value: JsonValue }>>();
  let watchCount = 0;

  // The app may name a conversation before its first prompt.
  const conversationId = (id: string) => conversations.id(id, true);

  const ops: SwiftOps = {
    ...contexts.readOps({}, context),
    ...contexts.waitOps(context),

    configure: async ({
      conversation,
      settings,
    }: InConversation & { settings: SwiftConversationSettings }) => {
      const id = await conversationId(conversation);
      await contexts.harness.commit((tx) => configure(tx, id, agentChange(settings)), context);
    },

    fork: async ({ conversation, to, at }: InConversation & { to: string; at?: number }) => {
      const source = await contexts.conversation(conversation, context);
      const [newest] = (await source.entries({}, 1, undefined, context)).items;
      const entry = (at as EntryId | undefined) ?? newest?.id;

      if (entry === undefined) {
        throw new Error("An empty conversation has nothing to fork");
      }

      await source.fork(
        entry,
        {
          ownership: { kind: "ownerless" },
          init: async (tx, id) => {
            const catalog = (await tx.doc(ConversationCatalog)).conversations;

            if (catalog[to]) {
              throw new Error(`There is already a conversation ${to}`);
            }

            catalog[to] = { id: Number(id), archived: false };
          },
        },
        context,
      );
    },

    reset: async ({ conversation, handoff }: InConversation & { handoff?: string }) => {
      await (await contexts.conversation(conversation, context)).reset(handoff, context);
    },

    compact: async ({ conversation, instructions }: InConversation & { instructions?: string }) => {
      const task = await (
        await contexts.conversation(conversation, context)
      ).compact(instructions, context);

      const { outcome } = (await contexts.harness.waitForTask<CompactionResult>(task, context))
        .state;

      if (outcome.status === "failed" || outcome.status === "faulted") {
        throw new Error(outcome.error.message);
      }

      return outcome.status === "completed" && outcome.result.submissionId !== undefined;
    },

    continueRun: async ({ conversation }: InConversation) => {
      await conversations.refuseWhileOthersWork(await conversationId(conversation));

      const submission = await (
        await contexts.conversation(conversation, context)
      ).submit({ type: "continue" }, context);

      return submission.id;
    },

    append: async ({
      conversation,
      ...entry
    }: InConversation & { kind: string; data?: JsonValue; text?: string }) => {
      await conversationId(conversation);
      await contexts.write(await contexts.conversation(conversation, context), entry, context);
    },

    messages: async ({ conversation }: InConversation) =>
      (await (await contexts.conversation(conversation, context)).context(context)).messages,

    usage: async ({ conversation }: { conversation?: string }) =>
      conversation === undefined
        ? contexts.harness.usage(context)
        : ((await contexts.harness.snapshot(
            UsageDoc,
            (await contexts.conversation(conversation, context)).id,
            context,
          )) ?? { models: {}, tools: {} }),

    settlement: ({ id }: { id: number }) => contexts.settlement(id as SubmissionId, context),

    startTask: async ({
      conversation,
      ...start
    }: InConversation & { task: string; input: JsonValue; background: boolean }) => {
      const id = await conversationId(conversation);

      const task = await contexts.harness.commit(
        (tx) => contexts.startTask(tx, start, { conversationId: id }),
        context,
      );

      contexts.harness.resume();

      return task;
    },

    tasks: async () => {
      const [{ tasks }, catalog] = await Promise.all([
        contexts.harness.inspect(context),
        contexts.catalog(context),
      ]);

      const appIds = new Map(Object.entries(catalog).map(([appId, { id }]) => [id, appId]));

      return tasks.map(({ record, state }) => ({
        id: record.id,
        name: record.kind,
        conversationID: appIds.get(Number(record.conversationId)),
        ownerID: record.owner,
        status: state.kind,
        input: record.input,
        isBackground: record.background,
      }));
    },

    sendSignal: (sent: { task: number; signal: string; key: string; value: JsonValue }) =>
      contexts.harness.signal(
        sent.task as TaskId,
        signalToken(sent.signal),
        sent.key,
        sent.value,
        context,
      ),

    commit: async ({ handler, conversation }: { handler: string; conversation?: string }) => {
      const id = conversation === undefined ? undefined : await conversationId(conversation);
      const target = id && (await contexts.harness.conversation(id, context));

      await contexts.harness.commit(
        (tx) => contexts.runCommit(handler, tx, id ? { conversationId: id } : {}, target, context),
        context,
      );

      contexts.harness.resume();
    },

    watchValue: async ({
      document,
      conversation,
      handler,
    }: {
      document: SwiftDocument;
      conversation?: string;
      handler: string;
    }) => {
      if (conversation !== undefined) {
        await conversationId(conversation);
      }

      const token = documentToken(document);
      const owner = (await contexts.owner({ document, conversation }, {})) as [ConversationId];

      // Pi only watches what exists.
      await contexts.harness.commit(async (tx) => void (await tx.doc(token, ...owner)), context);

      const watch = (await contexts.harness.watchDoc(token, ...owner, context))!;
      const id = ++watchCount;
      const send = (event: unknown) => swiftCall(contexts.native, handler, { event });

      watches.set(id, watch);
      await send(watch.value.value);
      watch.start(async (call) => {
        if (call.kind === "value") {
          await send(call.value.value);
        }
      });

      return id;
    },

    stopWatching: async ({ id }: { id: number }) => {
      const watch = watches.get(id);
      watches.delete(id);
      await watch?.stop();
    },
  };

  return {
    ops,
    close: async () => {
      await Promise.all([...watches.values()].map((watch) => watch.stop()));
      watches.clear();
    },
  };
}
