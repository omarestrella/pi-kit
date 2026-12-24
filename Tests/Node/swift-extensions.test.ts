import { describe, expect, it } from "vitest";
import { createRegistry, type Harness } from "@earendil-works/pi-durable";
import type { PiKitNative } from "../../src/host/native";
import { piContext } from "../../src/runtime/pi-context";
import { SwiftContexts } from "../../src/runtime/swift-context";
import { swiftExtension } from "../../src/runtime/swift-extensions";
import type { SwiftHookKind } from "../../src/wire";

/** One hook of an extension, answered by `reply`, called the way Pi calls it. */
function openHook(kind: SwiftHookKind, reply: unknown) {
  const events: unknown[] = [];
  const native = {
    runHandler: async (_callId: string, handler: string, event: string) => {
      events.push({ handler, ...JSON.parse(event) });

      return JSON.stringify(reply);
    },
  } as unknown as PiKitNative;

  const contexts = new SwiftContexts(native, createRegistry());
  contexts.harness = {
    snapshot: async () => ({ conversations: { chat: { id: 7, archived: false } } }),
  } as unknown as Harness;

  const extension = swiftExtension(contexts, {
    name: "test",
    tools: [],
    sections: [],
    hooks: [{ kind, handler: "swift-1" }],
    wraps: [],
    tasks: [],
  });

  const handlers = extension.hooks![0]!.handlers as Record<
    string,
    (...args: unknown[]) => Promise<unknown>
  >;

  const api = { conversationId: 7, taskId: 9 };

  return { events, call: (event: unknown) => handlers[kind]!(event, api, piContext) };
}

describe("Swift extensions", () => {
  const request = {
    model: { provider: "openai", id: "gpt", api: "openai-responses" },
    payload: { input: [], store: false },
  };

  it("hands the provider request to Swift and sends the body it returns", async () => {
    const body = { input: [], store: false, max_output_tokens: 9 };
    const { events, call } = openHook("beforeProviderRequest", body);

    expect(await call(request)).toEqual({ payload: body });
    expect(events).toEqual([
      {
        handler: "swift-1",
        context: { conversationID: "chat", taskID: 9 },
        event: {
          provider: "openai",
          modelID: "gpt",
          api: "openai-responses",
          body: request.payload,
        },
      },
    ]);
  });

  it("changes nothing when Swift returns nil", async () => {
    expect(await openHook("beforeProviderRequest", null).call(request)).toBeUndefined();
    expect(await openHook("beforeRequest", null).call({ messages: [] })).toBeUndefined();
    expect(await openHook("onYield", {}).call({ content: [] })).toBeUndefined();
  });

  it("lets Swift write the summary, decline it, or leave it to the model", async () => {
    const summary = { kind: "summary", summary: "They played dice." };
    const event = { messages: [{ role: "user", content: "Play" }] };

    expect(await openHook("beforeCompact", summary).call(event)).toEqual(summary);
    expect(await openHook("beforeCompact", { kind: "decline" }).call(event)).toEqual({
      kind: "decline",
    });

    expect(await openHook("beforeCompact", {}).call(event)).toBeUndefined();
  });
});
