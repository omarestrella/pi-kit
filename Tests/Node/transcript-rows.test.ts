import { expect, test } from "vitest";
import { promptEntryKind } from "../../src/runtime/documents";
import { builtInToolLabels, transcriptRows } from "../../src/runtime/transcript-rows";

const input = (id: number, requestId: string, prompt: string) => ({
  id,
  kind: promptEntryKind,
  data: { requestId, text: prompt },
  model: [{ role: "user", content: prompt, timestamp: 10 }],
});

test("committed entries become typed rows with labels", () => {
  const { rows, status } = transcriptRows({
    entries: [
      input(1, "first", "Make a counter"),
      {
        id: 2,
        kind: "pi.assistant",
        model: [
          {
            role: "assistant",
            content: [
              { type: "text", text: "Reading it" },
              { type: "toolCall", id: "read", name: "read", arguments: { path: "app.ts" } },
            ],
          },
        ],
      },
      {
        id: 3,
        kind: "pi.tool-result",
        model: [{ role: "toolResult", toolCallId: "read", toolName: "read", content: "source" }],
      },
    ],
    docs: {},
  });

  expect(rows).toEqual([
    expect.objectContaining({ kind: "user", id: "request:first", text: "Make a counter" }),
    expect.objectContaining({ kind: "assistant", text: "Reading it", streaming: false }),
    expect.objectContaining({
      kind: "tool",
      id: "tool:read",
      label: "Read file",
      subject: "app.ts",
      status: "done",
    }),
  ]);

  expect(status).toEqual({ busy: false });
});

test("live state adds the streaming answer, running tools, queued input, and an activity", () => {
  const { rows, status } = transcriptRows(
    {
      entries: [input(1, "first", "Make a counter")],
      docs: {
        "pi.live": {
          run: { taskId: 5, inputs: [1] },
          generation: {
            attempt: 1,
            message: { role: "assistant", content: [{ type: "text", text: "Work" }] },
          },
          tools: [{ callId: "photo", name: "take_photo", status: "running", taskId: 7 }],
        },
        "pi.inbox": {
          items: [
            { id: 4, entry: { kind: promptEntryKind, data: { requestId: "next", text: "And" } } },
          ],
        },
      },
    },
    { ...builtInToolLabels, take_photo: "Take a photo" },
  );

  expect(rows.map((row) => row.id)).toEqual([
    "request:first",
    "partial",
    "tool:photo",
    "request:next",
  ]);

  expect(rows.at(-1)).toMatchObject({ kind: "user", queued: true, submissionId: 4 });
  expect(rows[2]).toMatchObject({ name: "take_photo", label: "Take a photo", status: "running" });
  expect(status).toEqual({ busy: true, activity: "Take a photo" });
});

test("a finished tool row carries what the Swift tool returned for the transcript", () => {
  const result = (details: unknown) => ({
    id: 2,
    kind: "pi.tool-result",
    model: [
      {
        role: "toolResult",
        toolCallId: "photo",
        toolName: "take_photo",
        content: "Taken",
        details,
        timestamp: 20,
      },
    ],
  });

  const rows = (details: unknown) => transcriptRows({ entries: [result(details)], docs: {} }).rows;

  expect(rows({ swift: { width: 3 } })).toEqual([
    {
      kind: "tool",
      id: "tool:photo",
      name: "take_photo",
      label: "take_photo",
      status: "done",
      output: "Taken",
      details: { width: 3 },
      time: 20,
    },
  ]);

  // Pi's own tools keep details for themselves, such as an edit's diff.
  expect(rows({ diff: "-a +b" })[0]).not.toHaveProperty("details");
});

test("assistant rows carry visible reasoning, including messages that only reasoned", () => {
  const { rows } = transcriptRows({
    entries: [
      input(1, "first", "Make a counter"),
      {
        id: 2,
        kind: "pi.assistant",
        model: [
          {
            role: "assistant",
            content: [
              { type: "thinking", thinking: "Check the entry point first." },
              { type: "thinking", thinking: "", thinkingSignature: "opaque", redacted: true },
              { type: "toolCall", id: "read", name: "read", arguments: { path: "app.ts" } },
            ],
          },
        ],
      },
      {
        id: 3,
        kind: "pi.assistant",
        model: [
          {
            role: "assistant",
            content: [
              { type: "thinking", thinking: "  The counter needs two buttons.  " },
              { type: "text", text: "Building it" },
            ],
          },
        ],
      },
    ],
    docs: {},
  });

  const assistants = rows.filter((row) => row.kind === "assistant");

  expect(assistants).toEqual([
    expect.objectContaining({ text: "", reasoning: "Check the entry point first." }),
    expect.objectContaining({ text: "Building it", reasoning: "The counter needs two buttons." }),
  ]);
});

test("a failed request names its provider, and says when it has to be connected again", () => {
  const failure = (errorMessage: string) =>
    transcriptRows({
      entries: [
        input(1, "first", "Make a counter"),
        {
          id: 2,
          kind: "pi.assistant",
          model: [
            {
              role: "assistant",
              content: [],
              stopReason: "error",
              provider: "gateway",
              errorMessage,
            },
          ],
        },
      ],
      docs: {},
    }).rows.at(-1);

  expect(failure("API error (429)")).toEqual({
    kind: "error",
    id: "error:2",
    text: "API error (429)",
    provider: "gateway",
  });

  expect(failure("Provider is not configured: gateway")).toMatchObject({
    code: "missing_credentials",
  });
});

test("the answer of a new try replaces the part of the one that failed", () => {
  const answer = (id: number, text: string, stopReason: string) => ({
    id,
    kind: "pi.assistant",
    model: [{ role: "assistant", content: [{ type: "text", text }], stopReason }],
  });

  const texts = (entries: ReturnType<typeof input | typeof answer>[], live: object = {}) =>
    transcriptRows({
      entries: [input(1, "first", "Make a counter"), ...entries],
      docs: { "pi.live": live },
    }).rows.flatMap((row) => (row.kind === "assistant" ? [row.text] : []));

  const failed = answer(2, "I'm buil", "error");
  const partial = { role: "assistant", content: [{ type: "text", text: "I'm" }] };

  // The part stays until the new try has something to show.
  expect(texts([failed], { run: {}, generation: { retry: {} } })).toEqual(["I'm buil"]);
  expect(texts([failed], { run: {}, generation: { message: partial } })).toEqual(["I'm"]);
  expect(texts([failed, answer(3, "I'm building it", "stop")])).toEqual(["I'm building it"]);

  // What the person stopped stays when they go on with a new prompt.
  expect(
    texts([
      answer(2, "I'm buil", "aborted"),
      input(3, "second", "Go on"),
      answer(4, "Sure", "stop"),
    ]),
  ).toEqual(["I'm buil", "Sure"]);
});

test("a run the app's closing cut off says so, and one the person stopped does not", () => {
  const rows = (reason: string) =>
    transcriptRows({
      entries: [input(1, "first", "Make a counter")],
      docs: { "pi.live": { runFailure: { reason, detail: "The host stopped, on attempt 3" } } },
    }).rows;

  expect(rows("interrupted").at(-1)).toEqual({
    kind: "error",
    id: "error:1",
    text: "The app closed before the agent could finish. Send a message to continue.",
  });

  expect(rows("aborted").map((row) => row.kind)).toEqual(["user"]);
});
