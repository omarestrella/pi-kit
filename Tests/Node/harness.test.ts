import * as fs from "node:fs";
import * as os from "node:os";
import * as nodePath from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { createModels } from "@earendil-works/pi-ai";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxText,
  fauxToolCall,
} from "@earendil-works/pi-ai/providers/faux";
import type { ConversationId } from "@earendil-works/pi-durable";
import { openHarness as open } from "../../src/harness";
import { FolderExecutionEnv } from "../../src/host/folder-env";
import type { NativeDatabase, PiKitNative } from "../../src/host/native";
import { SqliteAdapter } from "../../src/host/sqlite";
import { SwiftRegistry } from "../../src/runtime/swift-registry";
import { piContext } from "../../src/runtime/pi-context";
import type {
  SwiftEntry,
  SwiftSettings,
  SwiftSubmission,
  SwiftTool,
  SwiftToolResult,
  SwiftViewChange,
} from "../../src/wire";
import { nodeDatabase } from "./support/node-database";
import { nodeFiles } from "./support/node-files";

const cleanups: (() => Promise<void> | void)[] = [];

afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) {
    await cleanup();
  }
});

async function openHarness(
  options: {
    tools?: SwiftTool[];
    settings?: SwiftSettings;
    runHandler?: PiKitNative["runHandler"];
    cancelCall?: PiKitNative["cancelCall"];
    database?: NativeDatabase;
    /** Holds back each change of a watched conversation. */
    beforeChange?: () => Promise<void>;
    /** A harness whose app dies is dropped, not closed. */
    dies?: boolean;
  } = {},
) {
  const root = fs.mkdtempSync(nodePath.join(os.tmpdir(), "pi-kit-"));
  cleanups.push(() => fs.rmSync(root, { recursive: true, force: true }));

  const faux = fauxProvider({ provider: "faux", models: [{ id: "faux-model" }] });
  const models = createModels();
  models.setProvider(faux.provider);

  const changes: SwiftViewChange[] = [];
  const changed: string[] = [];
  const registry = new SwiftRegistry({
    runHandler: async (callId, handler, call) => {
      if (handler === "watch") {
        await options.beforeChange?.();
        const { value } = JSON.parse(call).event;

        if (value) {
          changes.push(value);
        }

        return "null";
      }

      if (!options.runHandler) {
        throw new Error("no Swift functions");
      }

      return options.runHandler(callId, handler, call);
    },
    cancelCall: options.cancelCall ?? (() => {}),
  });

  registry.install({ builtIn: "files" });
  registry.install({
    name: "app",
    tools: options.tools ?? [],
    sections: [],
    hooks: [],
    wraps: [],
    tasks: [],
  });

  const { ops, harness } = await open({
    database: new SqliteAdapter(options.database ?? nodeDatabase()),
    models,
    registry,
    env: new FolderExecutionEnv(nodeFiles(root), {
      onChange: (paths) => changed.push(...paths),
    }),
    settings: options.settings,
  });

  if (!options.dies) {
    cleanups.push(async () => void (await ops.close!({} as never)));
  }

  const ask = async <Value>(op: string, args: object = {}) =>
    (await ops[op]!(args as never)) as Value;

  const start = async () => {
    const conversation = await ask<ConversationId>("createConversation", { settings: {} });
    await ask("configure", {
      conversation,
      settings: { model: { provider: "faux", modelId: "faux-model" } },
    });

    return conversation;
  };

  const submit = (conversation: ConversationId, requestID: string, text: string) =>
    ask<number>("submit", {
      conversation,
      submission: {
        type: "input",
        requestID,
        content: [{ type: "text", text }],
        whenBusy: "followUp",
      } satisfies SwiftSubmission,
    });

  const watch = (conversation: ConversationId) =>
    ask("watchConversation", { conversation, handler: "watch" });

  return {
    ask,
    start,
    submit,
    watch,
    idle: () => harness.waitForIdle(piContext),
    resume: () => harness.resume(),
    faux,
    root,
    changes,
    changed,
  };
}

const messages = (changes: SwiftViewChange[]) =>
  changes.flatMap((change) => change.entries).flatMap((entry) => entry.messages as any[]);

const texts = (entries: SwiftEntry[]) =>
  entries
    .flatMap((entry) => entry.messages as any[])
    .filter(({ role }) => role === "user" || role === "assistant")
    .map(({ content }) => (typeof content === "string" ? content : content[0].text));

function databasePath() {
  const folder = fs.mkdtempSync(nodePath.join(os.tmpdir(), "pi-kit-database-"));
  cleanups.push(() => fs.rmSync(folder, { recursive: true, force: true }));

  return nodePath.join(folder, "agent.sqlite");
}

/** A database whose app can die: after `kill`, nothing more is written. */
function mortalDatabase(path: string) {
  const live = nodeDatabase(path);
  let dead = false;

  const database: NativeDatabase = {
    rows: (sql, params) =>
      dead ? { ok: false, code: "unknown", message: "The app died" } : live.rows(sql, params),
    close: () => {},
  };

  return {
    database,
    kill() {
      dead = true;
      live.close();
    },
  };
}

describe("a harness", () => {
  it("runs a turn that edits the folder and sends the conversation as it grows", async () => {
    const { start, submit, watch, idle, faux, root, changes, changed } = await openHarness();
    faux.setResponses([
      fauxAssistantMessage(
        fauxToolCall("write", { path: "src/App.tsx", content: "export default 1\n" }),
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage(fauxText("I made the app.")),
    ]);

    const conversation = await start();
    await watch(conversation);
    expect(await submit(conversation, "request-1", "Make an app")).toBeGreaterThan(0);
    await idle();

    expect(fs.readFileSync(nodePath.join(root, "src/App.tsx"), "utf8")).toBe("export default 1\n");
    expect(changed).toEqual(["src/App.tsx"]);

    await expect
      .poll(() => messages(changes).at(-1))
      .toMatchObject({
        role: "assistant",
        content: [{ type: "text", text: "I made the app." }],
      });

    const ids = changes.flatMap((change) => change.entries.map(({ id }) => id));
    expect(ids).toEqual([...new Set(ids)].sort((a, b) => a - b));

    expect(changes.some(({ live }) => (live as { run?: object }).run)).toBe(true);
    expect(changes.at(-1)!.live).not.toHaveProperty("run");
  });

  it("submits a resent request once", async () => {
    const { start, submit, idle, faux } = await openHarness();
    faux.setResponses([fauxAssistantMessage(fauxText("Hello."))]);
    const conversation = await start();

    const first = await submit(conversation, "request-1", "Hi");
    const again = await submit(conversation, "request-1", "Hi");
    await idle();

    expect(again).toEqual(first);
    expect(faux.state.callCount).toBe(1);
  });

  it("keeps the agent inside the folder", async () => {
    const { start, submit, idle, faux, root } = await openHarness();
    faux.setResponses([
      fauxAssistantMessage(fauxToolCall("write", { path: "../escape.txt", content: "x" }), {
        stopReason: "toolUse",
      }),
      fauxAssistantMessage(fauxText("Could not.")),
    ]);

    await submit(await start(), "request-1", "Write outside");
    await idle();

    expect(fs.existsSync(nodePath.join(root, "..", "escape.txt"))).toBe(false);
  });

  const takePhoto: SwiftTool = {
    name: "take_photo",
    handler: "swift-photo",
    cancel: "swift-cancel",
    description: "Takes a photo.",
    parameters: {
      type: "object",
      properties: { zoom: { type: "integer", minimum: 1 } },
      required: ["zoom"],
    },
    rerunsAfterRestart: true,
    runsAlone: true,
    callers: ["model", "tools"],
    isDeferred: false,
  };

  const callPhoto = (args: Record<string, unknown>) =>
    fauxAssistantMessage(fauxToolCall("take_photo", args as never), { stopReason: "toolUse" });

  it("runs a Swift tool with checked arguments and gives the model its text and images", async () => {
    const calls: { name: string; args: unknown }[] = [];
    const reply: SwiftToolResult = {
      content: [
        { type: "text", text: "Taken" },
        { type: "image", data: "AAAA", mimeType: "image/webp" },
      ],
      isError: false,
      details: { width: 3 },
      endsRun: false,
    };

    const { start, submit, watch, idle, faux, changes } = await openHarness({
      tools: [takePhoto],
      runHandler: async (_callId, name, call) => {
        calls.push({ name, args: JSON.parse(call).event });

        return JSON.stringify(reply);
      },
    });

    let seen = "";
    faux.setResponses([
      callPhoto({ zoom: 0 }),
      callPhoto({ zoom: 2 }),
      (context) => {
        seen = JSON.stringify(context.messages);

        return fauxAssistantMessage(fauxText("Done."));
      },
    ]);

    const conversation = await start();
    await watch(conversation);
    await submit(conversation, "request-1", "Take one");
    await idle();

    // The first call broke the schema, so it never reached Swift.
    expect(calls).toEqual([{ name: "swift-photo", args: { zoom: 2 } }]);
    expect(seen).toContain("Validation failed");
    expect(seen).toContain('"data":"AAAA"');

    // What the app watches has no image data.
    const results = messages(changes).filter(({ role }) => role === "toolResult");
    expect(results.map(({ isError }) => isError)).toEqual([true, false]);
    expect(results[1]).toMatchObject({
      details: { width: 3 },
      content: [
        { type: "text", text: "Taken" },
        { type: "image", data: "", mimeType: "image/webp" },
      ],
    });
  });

  it("ends the run when a Swift tool says so", async () => {
    const { start, submit, idle, faux } = await openHarness({
      tools: [takePhoto],
      runHandler: async () =>
        JSON.stringify({
          content: [{ type: "text", text: "Taken" }],
          isError: false,
          endsRun: true,
        } satisfies SwiftToolResult),
    });

    faux.setResponses([callPhoto({ zoom: 1 }), fauxAssistantMessage(fauxText("Unused."))]);
    await submit(await start(), "request-1", "Take one");
    await idle();

    expect(faux.state.callCount).toBe(1);
  });

  it("cancels the Swift tool when the person stops the run, without waiting for it", async () => {
    const cancelled: string[] = [];
    let started: (callId: string) => void = () => {};

    const running = new Promise<string>((resolve) => (started = resolve));

    const { ask, start, submit, idle, faux } = await openHarness({
      tools: [takePhoto],
      runHandler: (callId) => {
        started(callId);

        return new Promise(() => {});
      },
      cancelCall: (callId) => cancelled.push(callId),
    });

    faux.setResponses([callPhoto({ zoom: 1 })]);
    const conversation = await start();
    await submit(conversation, "request-1", "Take one");
    const callId = await running;
    await ask("abort", { conversation, background: false });
    await idle();

    expect(cancelled).toEqual([callId]);
  });

  it("sends each entry of a long conversation once, and its newest part when it opens again", async () => {
    const path = databasePath();
    const first = await openHarness({ database: nodeDatabase(path) });
    first.faux.setResponses(
      Array.from({ length: 60 }, (_, turn) => fauxAssistantMessage(fauxText(`Answer ${turn}`))),
    );

    const conversation = await first.start();
    await first.watch(conversation);

    for (let turn = 0; turn < 60; turn++) {
      await first.submit(conversation, `request-${turn}`, `Question ${turn}`);
      await first.idle();
    }

    const expected = Array.from({ length: 60 }, (_, turn) => [
      `Question ${turn}`,
      `Answer ${turn}`,
    ]).flat();

    await expect
      .poll(() => texts(first.changes.flatMap((change) => change.entries)))
      .toEqual(expected);

    expect(first.changes.some(({ before }) => before !== undefined)).toBe(false);

    const second = await openHarness({ database: nodeDatabase(path) });
    await second.watch(conversation);
    const { entries, before } = second.changes[0]!;
    const earlier = await second.ask<SwiftEntry[]>("entries", {
      conversation,
      to: before,
      newestFirst: false,
      limit: 1000,
    });

    expect(entries).toHaveLength(50);
    expect(texts([...earlier, ...entries])).toEqual(expected);
  });

  it("sends the entries that Pi's view dropped while the app was busy", async () => {
    let isHeld = false;
    let release = () => {};

    const held = new Promise<void>((resolve) => (release = resolve));
    const { ask, start, watch, changes } = await openHarness({
      beforeChange: async () => {
        if (isHeld) {
          await held;
        }
      },
    });

    const conversation = await start();
    await watch(conversation);
    isHeld = true;

    for (let data = 0; data < 131; data++) {
      await ask("submit", { conversation, submission: { type: "write", kind: "app.note", data } });
    }

    release();
    await expect
      .poll(() => changes.flatMap(({ entries }) => entries.map(({ data }) => data)))
      .toEqual(Array.from({ length: 131 }, (_, data) => data));
  });

  it("refuses a second harness for a registry", async () => {
    const registry = new SwiftRegistry({ runHandler: async () => "null", cancelCall: () => {} });
    const options = () => ({
      database: new SqliteAdapter(nodeDatabase()),
      models: createModels(),
      registry,
    });

    const { ops } = await open(options());
    await expect(open(options())).rejects.toThrow("already belongs to a harness");
    await ops.close!({} as never);
  });

  it("stops resending a request the app keeps dying during", async () => {
    const path = databasePath();
    // Each request the app dies during counts as a try. The default wait before the next is seconds long.
    const settings = { retry: { maxRetries: 2, baseDelayMs: 1 } };
    let requests = 0;
    let conversation = 0 as ConversationId;

    for (let launch = 0; launch < 3; launch++) {
      const { database, kill } = mortalDatabase(path);
      const { start, submit, resume, faux } = await openHarness({ database, settings, dies: true });

      const requested = new Promise<void>((resolve) =>
        faux.setResponses([
          () => {
            requests++;
            resolve();

            return new Promise<never>(() => {});
          },
        ]),
      );

      if (launch === 0) {
        conversation = await start();
        await submit(conversation, "request-1", "Make an app");
      } else {
        resume();
      }

      await requested;
      kill();
    }

    const { submit, watch, idle, faux, changes } = await openHarness({
      database: nodeDatabase(path),
      settings,
    });

    await watch(conversation);
    await idle();

    expect(requests).toBe(3);
    expect(faux.state.callCount).toBe(0);
    await expect
      .poll(() => changes.at(-1)!.live)
      .toMatchObject({ runFailure: { reason: "interrupted" } });

    faux.setResponses([fauxAssistantMessage(fauxText("Here it is."))]);
    await submit(conversation, "request-2", "Go on");
    await idle();

    expect(faux.state.callCount).toBe(1);
  }, 20_000);
});
