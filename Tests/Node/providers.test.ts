import type { AssistantMessage } from "@earendil-works/pi-ai";
import { afterEach, describe, expect, it, vi } from "vitest";
import { modelCatalog } from "../../src/models/catalog";
import { vaultCredentialStore } from "../../src/models/credentials";
import { isConnected, providerModels, type ProviderHost } from "../../src/models/providers";
import type { SwiftCustomProvider, SwiftModel, SwiftProvider } from "../../src/wire";

const gateway: SwiftCustomProvider = {
  id: "gateway",
  builtIn: false,
  name: "Gateway",
  baseUrl: "https://gateway.example.com/v1",
  api: "openai-responses",
  needsCredential: true,
  headers: { "X-Client": "test" },
};

const model: SwiftModel = {
  id: "large",
  name: "Large",
  reasoning: ["low", "high"],
  images: true,
  contextWindow: 200_000,
  maxTokens: 64_000,
};

const key = JSON.stringify({ type: "api_key", key: "test-key" });
const signIn = (access: string, expires: number) =>
  JSON.stringify({ type: "oauth", access, refresh: `refresh-${access}`, expires });

/** The app's side: its saved credentials, and the models of its own provider. */
function app(saved: Record<string, string>, models: SwiftModel[] = [model]) {
  const state = { saved: { ...saved }, models, refreshes: 0 };
  const host: ProviderHost = {
    read: (id) => state.saved[id] ?? null,
    save: (id, credential) => {
      if (credential === null) {
        delete state.saved[id];
      } else {
        state.saved[id] = credential;
      }
    },
    refresh: async (id) => {
      state.refreshes += 1;

      return (state.saved[id] = signIn("fresh", Date.now() + 3_600_000));
    },
    models: () => JSON.stringify(state.models),
  };

  const open = (providers: SwiftProvider[]) =>
    providerModels(
      providers,
      vaultCredentialStore(
        host,
        providers.map(({ id }) => id),
      ),
      host,
    );

  return { state, open, catalog: (list: SwiftProvider[]) => modelCatalog(open(list), list) };
}

/** Runs one turn against a stubbed service that refuses it. */
async function turn(device: ReturnType<typeof app>, provider: SwiftCustomProvider) {
  const requests: Request[] = [];
  vi.stubGlobal("fetch", async (input: string | URL | Request, init?: RequestInit) => {
    requests.push(new Request(input, init));

    return Response.json({ error: { message: "No" } }, { status: 400 });
  });

  const models = device.open([provider]);
  const message = (await models.completeSimple(
    models.getModel(provider.id, "large")!,
    { messages: [{ role: "user", content: "Hello", timestamp: 1 }] } as never,
    { reasoning: "high" },
  )) as AssistantMessage;

  return { message, request: requests[0]!, body: await requests[0]!.json() };
}

afterEach(() => vi.unstubAllGlobals());

describe("the providers an app chose", () => {
  const openai: SwiftProvider = { id: "openai", builtIn: true };
  const anthropic: SwiftProvider = { id: "anthropic", builtIn: true };

  it("list the models of those with a credential, in the app's order", async () => {
    expect(await app({}).catalog([openai, anthropic, gateway])).toEqual([]);

    const models = await app({ anthropic: key, openai: key, gateway: key }).catalog([
      gateway,
      openai,
      anthropic,
    ]);

    expect(models[0]).toEqual({
      provider: "gateway",
      id: "large",
      name: "Large",
      reasoning: ["low", "high"],
      images: true,
      contextWindow: 200_000,
    });

    expect([...new Set(models.map(({ provider }) => provider))]).toEqual([
      "gateway",
      "openai",
      "anthropic",
    ]);

    for (const { reasoning } of models) {
      expect(reasoning.length).toBeGreaterThan(0);
      expect(reasoning).not.toContain("off");
    }
  });

  it("follow a list of models that changes", () => {
    const device = app({ gateway: key });
    const models = device.open([gateway]);
    expect(models.getModel("gateway", "small")).toBeUndefined();

    device.state.models = [{ ...model, id: "small", reasoning: ["none"] }];
    expect(models.getModel("gateway", "small")).toMatchObject({ reasoning: false });
  });

  it("refuse an unknown or repeated one", () => {
    expect(() => app({}).open([{ id: "nobody", builtIn: true }])).toThrow("no provider named");
    expect(() => app({}).open([openai, openai])).toThrow("already a provider");
  });
});

describe("a provider the app describes", () => {
  it("gets requests at its address, with its key and headers", async () => {
    const { request, body } = await turn(app({ gateway: key }), gateway);

    expect(request.url).toBe("https://gateway.example.com/v1/responses");
    expect(request.headers.get("authorization")).toBe("Bearer test-key");
    expect(request.headers.get("x-client")).toBe("test");
    expect(body).toMatchObject({ model: "large", reasoning: { effort: "high" } });
  });

  it.each([
    ["openai-completions", "https://gateway.example.com/v1/chat/completions"],
    ["anthropic-messages", "https://gateway.example.com/v1/messages"],
  ] as const)("can use %s", async (api, url) => {
    const baseUrl = api === "anthropic-messages" ? "https://gateway.example.com" : gateway.baseUrl;
    const { request } = await turn(app({ gateway: key }), { ...gateway, baseUrl, api });

    expect(request.url.split("?")[0]).toBe(url);
  });

  it("needs no credential when it says so", async () => {
    const local: SwiftCustomProvider = {
      ...gateway,
      id: "local",
      api: "openai-completions",
      needsCredential: false,
    };

    expect(isConnected([local], "local", undefined)).toBe(true);
    expect(isConnected([gateway], "gateway", undefined)).toBe(false);
    expect(await app({}).catalog([local])).toHaveLength(1);
    expect((await turn(app({}), local)).request.url).toContain("/chat/completions");
  });

  it("has the app refresh an expired sign-in, once for requests made together", async () => {
    const device = app({ gateway: signIn("old", 0) });
    const models = device.open([gateway]);
    const auth = await Promise.all([models.getAuth("gateway"), models.getAuth("gateway")]);

    expect(auth.map((result) => result?.auth.apiKey)).toEqual(["fresh", "fresh"]);
    expect(device.state.refreshes).toBe(1);
  });

  it("says which provider to connect again when its credential is gone", async () => {
    const models = app({}).open([gateway]);
    const message = await models.completeSimple(models.getModel("gateway", "large")!, {
      messages: [{ role: "user", content: "Hello", timestamp: 1 }],
    } as never);

    // transcript-rows.ts reads this text.
    expect(message.errorMessage).toContain("Provider is not configured: gateway");
  });
});
