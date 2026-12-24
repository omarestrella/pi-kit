import { defineDoc, type ConversationId, type JsonObject } from "@earendil-works/pi-durable";

export type JsonValue = JsonObject[string];

/** The transcript entry of one prompt. Its model message is what the model reads. */
export const promptEntryKind = "pikit.prompt";

export type PromptEntry = { requestId: string; text: string };

/** The app's conversation ids, and Pi's id for each. `parent` started a conversation of its own. */
export const ConversationCatalog = defineDoc<{
  conversations: Record<string, { id: number; archived: boolean; parent?: string }>;
}>({
  kind: "pikit.conversations",
  version: 1,
  scope: "session",
  checkpointWhen: () => false,

  initial: () => ({ conversations: {} }),
});

export const asConversationId = (value: number) => {
  if (!Number.isSafeInteger(value) || value <= 0) {
    throw new Error("Invalid Pi conversation ID");
  }

  return value as ConversationId;
};
