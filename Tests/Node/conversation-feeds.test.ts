import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import type { WatchHandle } from "@earendil-works/pi-durable";
import type { TranscriptUpdate } from "../../src/wire";
import { expect, test } from "vitest";
import { promptEntryKind } from "../../src/runtime/documents";
import { ConversationFeeds } from "../../src/runtime/conversation-feeds";
import { transcriptRows, type TranscriptSource } from "../../src/runtime/transcript-rows";

const input = (id: number, requestId: string, prompt: string) => ({
  id,
  kind: promptEntryKind,
  data: { requestId, text: prompt },
  model: [{ role: "user", content: prompt, timestamp: 10 }],
});

const reply = (id: number, text: string) => ({
  id,
  kind: "pi.assistant",
  model: [{ role: "assistant", content: [{ type: "text", text }] }],
});

/** Every entry storage keeps; Pi's watched view holds only the recent ones. */
const stored = [
  input(1, "first", "Make a bocce game"),
  reply(2, "Setting up the court"),
  reply(3, "Rolling the balls"),
  reply(4, "Scoring the frame"),
  input(5, "second", "Add a scoreboard"),
];

function view(fromEntryId: number): TranscriptSource {
  return { entries: stored.filter((entry) => entry.id >= fromEntryId), docs: {} };
}

function harness(initialView: TranscriptSource, history: TranscriptSource["entries"] = stored) {
  const frames: TranscriptUpdate[] = [];
  let publish: (value: TranscriptSource) => Promise<void> = async () => {};

  const watch = {
    value: initialView,
    start(listener: Parameters<WatchHandle<TranscriptSource>["start"]>[0]) {
      publish = (value) =>
        listener({ kind: "value", value, ops: [], retired: false }, BACKGROUND_CONTEXT);
    },
    closed: new Promise<void>(() => {}),
    stop: async () => {},
  } as unknown as WatchHandle<TranscriptSource>;

  const feeds = new ConversationFeeds(
    async () => watch,
    async (_, beforeEntryId) =>
      transcriptRows({ entries: history.filter((entry) => entry.id < beforeEntryId), docs: {} })
        .rows,
    (update) => frames.push(update),
  );

  return { feeds, frames, publish: (value: TranscriptSource) => publish(value) };
}

test("watching a long conversation sends the stored rows before the view too", async () => {
  const { feeds, frames } = harness(view(3));

  await feeds.start("conversation");

  expect(frames[0]?.reset).toBe(true);
  expect(frames[0]?.rows.map((row) => row.id)).toEqual(
    transcriptRows({ entries: stored, docs: {} }).rows.map((row) => row.id),
  );
});

test("the view moving forward removes no rows from clients", async () => {
  const { feeds, frames, publish } = harness(view(1));
  await feeds.start("conversation");

  await publish(view(4));

  expect(frames.flatMap((frame) => frame.removed)).toEqual([]);
});

test("rows a new commit adds still arrive once the view has moved", async () => {
  const { feeds, frames, publish } = harness(view(3));
  await feeds.start("conversation");

  await publish({ entries: [...view(3).entries, reply(6, "Scoreboard added")], docs: {} });

  const added = frames.at(-1)?.rows.map((row) => row.id) ?? [];
  expect(added).toHaveLength(1);
  expect(frames.at(-1)?.reset).toBe(false);
});

test("a tool result keeps its call's place and subject when the view starts between them", async () => {
  const call = {
    id: 6,
    kind: "pi.assistant",
    model: [
      {
        role: "assistant",
        content: [{ type: "toolCall", id: "read", name: "read", arguments: { path: "app.ts" } }],
      },
    ],
  };

  const result = {
    id: 7,
    kind: "pi.tool-result",
    model: [{ role: "toolResult", toolCallId: "read", toolName: "read", content: "source" }],
  };

  const entries = [...stored, call, result, reply(8, "Read it")];
  const { rows } = transcriptRows({ entries, docs: {} });
  const { feeds, frames } = harness({ entries: entries.slice(-2), docs: {} }, entries);

  await feeds.start("conversation");

  expect(frames[0]?.rows).toEqual(rows);
});
