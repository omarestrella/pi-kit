import type { Models } from "@earendil-works/pi-ai";
import type {
  ConversationId,
  Cursor,
  Harness,
  Storage,
  SubmissionId,
  TaskId,
} from "@earendil-works/pi-durable";
import type { Content } from "../wire";
import {
  ConversationCatalog,
  asConversationId,
  promptEntryKind,
  type PromptEntry,
} from "./documents";
import { piContext } from "./pi-context";
import { checkImages } from "./prompt-content";
import { transcriptRows, type ToolLabels } from "./transcript-rows";

/** A failure the app shows as is: `code` says which. */
export class AgentError extends Error {
  constructor(
    readonly code: "invalid_command" | "session_busy" | "missing_credentials" | "unknown_model",
    message: string,
  ) {
    super(message);
    this.name = "AgentError";
  }
}

export type Reasoning = "none" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max";

export type SubmitInput = {
  conversationId: string;
  /** The app's id for this prompt; resending it never submits twice. */
  requestId: string;
  /** What the transcript shows. */
  text: string;
  /** What the model reads: the text and anything the app adds to it. */
  content: Content[];
  model: { provider: string; modelId: string };
  reasoning: Reasoning;
  whenBusy: "followUp" | "steer";
};

/**
 * The folder's conversations on one Pi harness. One conversation works at a
 * time, since all of them edit the same files.
 */
export class Conversations {
  private admission: Promise<unknown> = Promise.resolve();

  constructor(
    readonly harness: Harness,
    readonly storage: Storage,
    readonly models: Models,
    /** Whether a provider has the credential it needs. */
    private readonly isConnected: (provider: string) => Promise<boolean>,
    readonly labels: ToolLabels,
  ) {}

  private serial<T>(operation: () => Promise<T>) {
    const work = this.admission.then(operation);
    this.admission = work.catch(() => {});

    return work;
  }

  async id(conversationId: string, create = false): Promise<ConversationId> {
    const existing = (await this.catalog())[conversationId];

    if (existing) {
      return asConversationId(existing.id);
    }

    if (!create) {
      throw new AgentError("invalid_command", "Conversation does not exist");
    }

    return this.harness.commit(async (tx) => {
      const { conversations } = await tx.doc(ConversationCatalog);

      if (!conversations[conversationId]) {
        const conversation = await tx.createConversation({ ownership: { kind: "ownerless" } });
        conversations[conversationId] = { id: Number(conversation.id), archived: false };
      }

      return asConversationId(conversations[conversationId]!.id);
    }, piContext);
  }

  async watch(conversationId: string) {
    const conversation = await this.harness.conversation(
      await this.id(conversationId, true),
      piContext,
    );

    return conversation!.watch(piContext);
  }

  submit(input: SubmitInput) {
    return this.serial(async () => {
      if (!input.content.length) {
        throw new AgentError("invalid_command", "A prompt needs text or an image");
      }

      checkImages(input.content);

      const { provider, modelId } = input.model;

      if (!(await this.isConnected(provider))) {
        throw new AgentError("missing_credentials", `Connect ${provider} before using ${modelId}`);
      }

      if (!this.models.getModel(provider, modelId)) {
        throw new AgentError("unknown_model", `${provider}/${modelId} is not an available model`);
      }

      const id = await this.id(input.conversationId, true);
      const prior = await this.storage.submissionByRequest(id, input.requestId, piContext);

      // Pi's request ID is the only idempotency for a resent prompt.
      if (prior) {
        return { submissionId: Number(prior.id) };
      }

      if ((await this.catalog())[input.conversationId]?.archived) {
        throw new AgentError("invalid_command", "Conversation is archived");
      }

      const inspection = await this.refuseWhileOthersWork(id);
      const conversation = (await this.harness.conversation(id, piContext))!;
      const current = await conversation.agent(piContext);
      const busy = inspection.tasks.some(
        ({ record }) => !record.background && record.conversationId === id,
      );

      const thinking = input.reasoning === "none" ? "off" : input.reasoning;

      if (
        busy &&
        (current.model?.provider !== provider ||
          current.model?.modelId !== modelId ||
          current.thinkingLevel !== thinking)
      ) {
        throw new AgentError(
          "session_busy",
          "Wait for this conversation to finish before changing its model or reasoning",
        );
      }

      if (!busy) {
        await conversation.configure(
          { model: { provider, modelId }, thinkingLevel: thinking },
          piContext,
        );
      }

      const entry: PromptEntry = { requestId: input.requestId, text: input.text };

      const submission = await conversation.submit(
        {
          type: "input",
          requestId: input.requestId,
          content: input.content,
          whenBusy: input.whenBusy,
          entry: { kind: promptEntryKind, data: entry },
        },
        piContext,
      );

      return { submissionId: Number(submission.id) };
    });
  }

  /** The live work, once it is clear that only this conversation, and those it started, have any. */
  async refuseWhileOthersWork(id: ConversationId) {
    const [inspection, catalog] = await Promise.all([
      this.harness.inspect(piContext),
      this.catalog(),
    ]);

    const names = new Map(Object.entries(catalog).map(([name, { id }]) => [id, name]));

    /** The conversation the person started, which a tool or task may have started more from. */
    const root = (conversation: ConversationId) => {
      let name = names.get(Number(conversation));

      while (name !== undefined && catalog[name]?.parent !== undefined) {
        name = catalog[name]!.parent;
      }

      return name;
    };

    const isOther = (work: { conversationId: ConversationId }) =>
      root(work.conversationId) !== root(id);

    if (
      inspection.tasks.some(({ record }) => !record.background && isOther(record)) ||
      inspection.submissions.some(isOther)
    ) {
      throw new AgentError(
        "session_busy",
        "Another conversation is working; finish or stop it first",
      );
    }

    return inspection;
  }

  async abort(conversationId: string, submissionId?: number) {
    const id = await this.id(conversationId);

    if (submissionId === undefined) {
      await (await this.harness.conversation(id, piContext))!.abort(piContext);

      return;
    }

    const submission = await this.storage.submission(submissionId as SubmissionId, piContext);

    if (submission?.conversationId !== id) {
      throw new AgentError("invalid_command", "Submission does not belong to this conversation");
    }

    await this.harness.abortSubmission(submission.id, piContext, submission.conversationId);
  }

  async cancelTask(conversationId: string, taskId: number) {
    const id = await this.id(conversationId);
    const task = await this.storage.task(taskId as TaskId, piContext);

    if (!task || task.conversationId !== id) {
      throw new AgentError("invalid_command", "Task does not belong to this conversation");
    }

    await this.harness.abortTask(task.id, piContext);
  }

  /** Rows for the stored entries before `entryId`, the part of the conversation Pi's watch leaves out. */
  async rowsBefore(conversationId: string, entryId: number) {
    const id = await this.id(conversationId, true);
    const entries: Parameters<typeof transcriptRows>[0]["entries"][number][] = [];
    // An error row only ever ends a conversation, and these entries come before its end.
    const rows = () =>
      transcriptRows({ entries, docs: {} }, this.labels).rows.filter((row) => row.kind !== "error");

    let cursor: Cursor | undefined;

    do {
      const page = await this.storage.scanEntries(
        { conversationId: id, order: "ascending" },
        100,
        cursor,
        piContext,
      );

      for (const entry of page.items) {
        if (entry.id >= entryId) {
          return rows();
        }

        entries.push(entry);
      }

      cursor = page.next ?? undefined;
    } while (cursor);

    return rows();
  }

  /** Every conversation the app started, not those of its tools and tasks. */
  async appConversations() {
    return Object.entries(await this.catalog())
      .filter(([, { parent }]) => parent === undefined)
      .map(([id]) => id);
  }

  async catalog() {
    return (await this.harness.snapshot(ConversationCatalog, piContext))?.conversations ?? {};
  }

  async archive(conversationId: string, archived: boolean) {
    const id = await this.id(conversationId, true);

    if (
      archived &&
      (await this.harness.inspect(piContext)).tasks.some(
        ({ record }) => record.conversationId === id,
      )
    ) {
      throw new AgentError(
        "invalid_command",
        "Finish or cancel conversation work before archiving",
      );
    }

    await this.harness.commit(async (tx) => {
      const catalog = await tx.doc(ConversationCatalog);
      catalog.conversations[conversationId]!.archived = archived;
    }, piContext);
  }
}
