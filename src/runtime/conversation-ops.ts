import type { Context } from "@earendil-works/chord/context";
import {
  UsageDoc,
  type CompactionResult,
  type ConversationId,
  type EntryId,
  type SubmissionId,
} from "@earendil-works/pi-durable";
import type { SwiftOps } from "../host/swift-call";
import type { SwiftConversationSettings, SwiftSubmission } from "../wire";
import { agentChange, submissionDraft, type SwiftContexts } from "./swift-context";

type InConversation = { conversation: ConversationId };

/** Pi's `Conversation` and `Submission`, for the app and for tools and tasks alike. */
export function conversationOps(contexts: SwiftContexts, context: Context): SwiftOps {
  const at = ({ conversation }: InConversation) => contexts.conversation(conversation, context);

  return {
    configure: async ({
      settings,
      ...place
    }: InConversation & { settings: SwiftConversationSettings }) =>
      (await at(place)).configure(agentChange(settings), context),

    submit: async ({ submission, ...place }: InConversation & { submission: SwiftSubmission }) =>
      (await (await at(place)).submit(submissionDraft(submission), context)).id,

    settlement: ({ id }: { id: number }) => contexts.settlement(id as SubmissionId, context),

    abortSubmission: ({ id }: { id: number }) =>
      contexts.harness.abortSubmission(id as SubmissionId, context),

    abort: async ({ background, ...place }: InConversation & { background: boolean }) => {
      await (await at(place)).abort(context, { background });
    },

    reset: async ({ handoff, ...place }: InConversation & { handoff?: string }) =>
      (await at(place)).reset(handoff, context),

    /** Whether anything was summarized. */
    compact: async ({ instructions, ...place }: InConversation & { instructions?: string }) => {
      const task = await (await at(place)).compact(instructions, context);
      const { outcome } = (await contexts.harness.waitForTask<CompactionResult>(task, context))
        .state;

      if (outcome.status === "failed" || outcome.status === "faulted") {
        throw new Error(outcome.error.message);
      }

      return outcome.status === "completed" && outcome.result.submissionId !== undefined;
    },

    fork: async ({ entry, ...place }: InConversation & { entry?: number }) => {
      const source = await at(place);
      const [newest] = (await source.entries({}, 1, undefined, context)).items;
      const last = (entry as EntryId | undefined) ?? newest?.id;

      if (last === undefined) {
        throw new Error("An empty conversation has nothing to fork");
      }

      return (await source.fork(last, { ownership: { kind: "ownerless" } }, context)).id;
    },

    messages: async (place: InConversation) => (await (await at(place)).context(context)).messages,

    conversationUsage: async ({ conversation }: InConversation) =>
      (await contexts.harness.snapshot(UsageDoc, conversation, context)) ?? {
        models: {},
        tools: {},
      },

    waitForConversation: async (place: InConversation) => (await at(place)).waitForIdle(context),
  };
}
