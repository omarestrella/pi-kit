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
import { Agent, type AgentOptions } from "../../src/agent";
import type { NativeDatabase } from "../../src/host/native";
import { SqliteAdapter } from "../../src/host/sqlite";
import type {
  SwiftExtension,
  SwiftSettings,
  SwiftTool,
  SwiftToolResult,
  TranscriptUpdate,
} from "../../src/wire";
import { nodeDatabase } from "./support/node-database";
import { nodeFiles } from "./support/node-files";

const cleanups: (() => Promise<void> | void)[] = [];

afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) {
    await cleanup();
  }
});

async function openAgent(
  options: {
    credentials?: Record<string, string>;
    tools?: SwiftTool[];
    extensions?: SwiftExtension[];
    settings?: SwiftSettings;
    native?: Partial<AgentOptions["native"]>;
    database?: NativeDatabase;
    /** An agent whose app dies is dropped, not closed. */
    dies?: boolean;
  } = {},
) {
  const root = fs.mkdtempSync(nodePath.join(os.tmpdir(), "pi-kit-"));
  cleanups.push(() => fs.rmSync(root, { recursive: true, force: true }));
  fs.writeFileSync(nodePath.join(root, "package.json"), '{ "name": "app" }\n');

  const faux = fauxProvider({ provider: "faux", models: [{ id: "faux-model" }] });
  const saved = new Map(
    Object.entries(options.credentials ?? { faux: '{"type":"api_key","key":"test"}' }),
  );

  const frames: TranscriptUpdate[] = [];
  const changed: string[] = [];
  const agent = await Agent.open({
    database: new SqliteAdapter(options.database ?? nodeDatabase()),
    native: {
      files: nodeFiles(root),
      runHandler: async () => {
        throw new Error("no Swift functions");
      },
      cancelCall: () => {},
      ...options.native,
    },
    instructions: "You build apps.",
    providers: [{ id: "faux", builtIn: true }],
    hasFileTools: true,
    tools: options.tools ?? [],
    extensions: options.extensions ?? [],
    settings: options.settings,
    host: {
      read: (id) => saved.get(id) ?? null,
      save: (id, value) => (value === null ? saved.delete(id) : saved.set(id, value)),
      refresh: async () => {
        throw new Error("no sign-in");
      },
      models: () => "[]",
    },
    transcript: (update) => frames.push(update),
    filesChanged: (paths) => changed.push(...paths),
    models: (credentials) => {
      const models = createModels({ credentials });
      models.setProvider(faux.provider);

      return models;
    },
  });

  if (!options.dies) {
    cleanups.push(() => agent.close());
  }

  return { agent, faux, root, frames, changed };
}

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

const submit = (requestId: string, prompt: string) => ({
  conversationId: "conversation-1",
  requestId,
  text: prompt,
  content: [{ type: "text" as const, text: prompt }],
  model: { provider: "faux", modelId: "faux-model" },
  reasoning: "none" as const,
  whenBusy: "followUp" as const,
});

describe("Agent", () => {
  it("runs a turn that edits the folder and reports transcript rows", async () => {
    const { agent, faux, root, frames, changed } = await openAgent();
    faux.setResponses([
      fauxAssistantMessage(
        fauxToolCall("write", {
          path: "src/App.tsx",
          content: "export default function App() {}\n",
        }),
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage(fauxText("I made the app.")),
    ]);

    await agent.watch("conversation-1");
    const receipt = await agent.submit(submit("request-1", "Make an app"));
    await agent.waitForIdle();

    expect(receipt.submissionId).toBeGreaterThan(0);
    expect(fs.readFileSync(nodePath.join(root, "src/App.tsx"), "utf8")).toBe(
      "export default function App() {}\n",
    );

    expect(changed).toEqual(["src/App.tsx"]);

    const rows = new Map(frames.flatMap((frame) => frame.rows.map((row) => [row.id, row])));
    const kinds = [...rows.values()].map((row) => row.kind);
    expect(kinds).toContain("user");
    expect(JSON.stringify([...rows.values()])).toContain("I made the app.");
    expect(JSON.stringify([...rows.values()])).toContain("Write file");
    expect(frames.at(-1)?.status).toMatchObject({ busy: false });
  });

  it("submits a resent request once", async () => {
    const { agent, faux } = await openAgent();
    faux.setResponses([fauxAssistantMessage(fauxText("Hello."))]);

    const first = await agent.submit(submit("request-1", "Hi"));
    const again = await agent.submit(submit("request-1", "Hi"));
    await agent.waitForIdle();

    expect(again).toEqual(first);
    expect(faux.state.callCount).toBe(1);
  });

  it("asks for a key before using a provider without one", async () => {
    const { agent } = await openAgent({ credentials: {} });

    await expect(agent.submit(submit("request-1", "Hi"))).rejects.toMatchObject({
      code: "missing_credentials",
    });
  });

  it("keeps the agent inside the folder", async () => {
    const { agent, faux, root } = await openAgent();
    faux.setResponses([
      fauxAssistantMessage(fauxToolCall("write", { path: "../escape.txt", content: "x" }), {
        stopReason: "toolUse",
      }),
      fauxAssistantMessage(fauxText("Could not.")),
    ]);

    await agent.submit(submit("request-1", "Write outside"));
    await agent.waitForIdle();

    expect(fs.existsSync(nodePath.join(root, "..", "escape.txt"))).toBe(false);
  });

  const takePhoto: SwiftTool = {
    name: "take_photo",
    handler: "swift-photo",
    cancel: "swift-cancel",
    label: "Take a photo",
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

    const { agent, faux, frames } = await openAgent({
      tools: [takePhoto],
      native: {
        runHandler: async (_callId, name, call) => {
          calls.push({ name, args: JSON.parse(call).event });

          return JSON.stringify(reply);
        },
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

    await agent.watch("conversation-1");
    await agent.submit(submit("request-1", "Take one"));
    await agent.waitForIdle();

    // The first call broke the schema, so it never reached Swift.
    expect(calls).toEqual([{ name: "swift-photo", args: { zoom: 2 } }]);
    expect(seen).toContain("Validation failed");
    expect(seen).toContain('"data":"AAAA"');

    const rows = frames.flatMap((frame) => frame.rows);
    expect(rows).toContainEqual(
      expect.objectContaining({ label: "Take a photo", status: "done", details: { width: 3 } }),
    );

    // The model reads the failure in tags; the person does not.
    expect(seen).toContain("<harness>");
    expect(JSON.stringify(rows)).not.toContain("harness>");
    expect(rows).toContainEqual(
      expect.objectContaining({
        status: "failed",
        output: expect.stringContaining("Validation failed"),
      }),
    );
  });

  it("ends the run when a Swift tool says so", async () => {
    const { agent, faux } = await openAgent({
      tools: [takePhoto],
      native: {
        runHandler: async () =>
          JSON.stringify({
            content: [{ type: "text", text: "Taken" }],
            isError: false,
            endsRun: true,
          } satisfies SwiftToolResult),
      },
    });

    faux.setResponses([callPhoto({ zoom: 1 }), fauxAssistantMessage(fauxText("Unused."))]);
    await agent.submit(submit("request-1", "Take one"));
    await agent.waitForIdle();

    expect(faux.state.callCount).toBe(1);
  });

  it("cancels the Swift tool when the person stops the run, without waiting for it", async () => {
    const cancelled: string[] = [];
    let started: (callId: string) => void = () => {};

    const running = new Promise<string>((resolve) => (started = resolve));

    const { agent, faux } = await openAgent({
      tools: [takePhoto],
      native: {
        runHandler: (callId) => {
          started(callId);

          return new Promise(() => {});
        },
        cancelCall: (callId) => cancelled.push(callId),
      },
    });

    faux.setResponses([callPhoto({ zoom: 1 })]);
    await agent.submit(submit("request-1", "Take one"));
    const callId = await running;
    await agent.conversations.abort("conversation-1");
    await agent.waitForIdle();

    expect(cancelled).toEqual([callId]);
  });

  it("sends the whole of a conversation longer than Pi's view, once it reopens too", async () => {
    const path = databasePath();
    const { agent, faux, frames } = await openAgent({ database: nodeDatabase(path) });
    faux.setResponses(
      Array.from({ length: 60 }, (_, turn) => fauxAssistantMessage(fauxText(`Answer ${turn}`))),
    );

    await agent.watch("conversation-1");

    for (let turn = 0; turn < 60; turn++) {
      await agent.submit(submit(`request-${turn}`, `Question ${turn}`));
      await agent.waitForIdle();
    }

    const expected = Array.from({ length: 60 }, (_, turn) => [
      `Question ${turn}`,
      `Answer ${turn}`,
    ]);

    const texts = (rows: TranscriptUpdate["rows"]) =>
      rows.map((row) => (row.kind === "user" || row.kind === "assistant" ? row.text : row.kind));

    expect(frames.flatMap((frame) => frame.removed).filter((id) => id !== "partial")).toEqual([]);

    const reopened = await openAgent({ database: nodeDatabase(path) });
    await reopened.agent.watch("conversation-1");

    expect(texts(reopened.frames[0]!.rows)).toEqual(expected.flat());
  });

  it("stops resending a request the app keeps dying during", async () => {
    const path = databasePath();
    // Each request the app dies during counts as a try. The default wait before the next is seconds long.
    const settings = { retry: { maxRetries: 2, baseDelayMs: 1 } };
    let requests = 0;

    for (let launch = 0; launch < 3; launch++) {
      const { database, kill } = mortalDatabase(path);
      const { agent, faux } = await openAgent({ database, settings, dies: true });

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
        await agent.submit(submit("request-1", "Make an app"));
      }

      await requested;
      kill();
    }

    const { agent, faux, frames } = await openAgent({ database: nodeDatabase(path), settings });
    await agent.watch("conversation-1");
    await agent.waitForIdle();

    expect(requests).toBe(3);
    expect(faux.state.callCount).toBe(0);
    expect(frames.at(-1)?.status).toEqual({ busy: false });
    expect(frames.flatMap((frame) => frame.rows)).toContainEqual(
      expect.objectContaining({ kind: "error", text: expect.stringContaining("The app closed") }),
    );

    faux.setResponses([fauxAssistantMessage(fauxText("Here it is."))]);
    await agent.submit(submit("request-2", "Go on"));
    await agent.waitForIdle();

    expect(faux.state.callCount).toBe(1);
  }, 20_000);
});
