import type { ConversationView, EntryId, EntryRecord } from "@earendil-works/pi-durable";
import { swiftDetails } from "../tools/swift-tools";
import type { SwiftEntry, SwiftViewChange } from "../wire";

type Json = any;

const withoutImageData = (content: Json) =>
  Array.isArray(content)
    ? content.map((part) => (part?.type === "image" ? { ...part, data: "" } : part))
    : content;

const swiftMessage = (message: Json) => ({
  ...message,
  content: withoutImageData(message.content),
  ...(message.details === undefined ? {} : { details: swiftDetails(message.details) }),
});

export const swiftEntry = ({ id, kind, data, model, byTaskId }: EntryRecord): SwiftEntry => ({
  id,
  kind,
  data,
  messages: (model ?? []).map(swiftMessage),
  taskID: byTaskId,
});

/** What changed since the entry `last`, which is undefined before the first change. */
export async function viewChange(
  view: ConversationView,
  last: EntryId | undefined,
  /** The entries after `from` and before `to`, which Pi's view has already dropped. */
  between: (from: EntryId, to: EntryId) => Promise<EntryRecord[]>,
): Promise<SwiftViewChange> {
  const [first] = view.entries;
  const missed =
    last !== undefined && first && view.before !== undefined && view.before > last
      ? await between(last, first.id)
      : [];

  const fresh = view.entries.filter((entry) => last === undefined || entry.id > last);
  const live = view.docs["pi.live"] as Json;
  const inbox = (view.docs["pi.inbox"] as Json)?.items ?? [];

  return {
    entries: [...missed, ...fresh].map(swiftEntry),
    ...(last === undefined && view.before !== undefined ? { before: view.before } : {}),
    live: live
      ? {
          ...live,
          ...(live.tools
            ? {
                tools: live.tools.map((slot: Json) => ({
                  ...slot,
                  details: swiftDetails(slot.details),
                })),
              }
            : {}),
        }
      : {},
    inbox: inbox.map((item: Json) => ({ ...item, content: withoutImageData(item.content) })),
  };
}
