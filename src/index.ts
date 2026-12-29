// Installs the web platform the modules after it use as they load.
import "./platform";
import type { Models } from "@earendil-works/pi-ai";
import { ConversationBusy, ConversationIdle } from "@earendil-works/pi-durable";
import { openHarness } from "./harness";
import { FolderExecutionEnv, type ReadOnlyFolder } from "./host/folder-env";
import { native } from "./host/native";
import { SqliteAdapter } from "./host/sqlite";
import { answerSwift, type SwiftOps } from "./host/swift-call";
import { catalogModel, modelCatalog } from "./models/catalog";
import { vaultCredentialStore } from "./models/credentials";
import { providerModels, type ProviderHost } from "./models/providers";
import { scriptedModels, type ScriptedTurn } from "./models/scripted";
import { SwiftRegistry } from "./runtime/swift-registry";
import type { PiKitExtension, SwiftExtension, SwiftProvider, SwiftSettings } from "./wire";

declare global {
  // eslint-disable-next-line no-var
  var piKit: PiKitEntry;
}

/** Asked of the call Pi made to Swift, of one harness, or of neither, such as to make something. */
type Question = { call?: string; harness?: number; op: string; args: unknown };

type Outcome = { ok: true; value: unknown } | { ok: false; code: string; message: string };

export type PiKitEntry = {
  /** Answers a question, given as JSON, with a JSON outcome. It starts at once, so questions keep their order. */
  ask(question: string): Promise<string>;
  /** Answers a question that needs no waiting. */
  run(question: string): string;
};

type Environment = { id: number; readOnlyFolder?: ReadOnlyFolder; hiddenNames: string[] };

// What Swift made, by the id Swift gave it.
const catalogs = new Map<number, { models: Models; providers: SwiftProvider[] }>();
const registries = new Map<number, SwiftRegistry>();
const harnesses = new Map<number, SwiftOps>();

function made<Value>(all: Map<number, Value>, id: number, name: string) {
  const value = all.get(id);

  if (!value) {
    throw new Error(`The ${name} is closed`);
  }

  return value;
}

const providerHost = (id: number): ProviderHost => ({
  read: (provider) => native().credential(id, provider),
  save: (provider, credential) => native().saveCredential(id, provider, credential),
  refresh: (provider) => native().refreshCredential(id, provider),
  models: (provider) => native().providerModels(id, provider),
});

const environment = ({ id, readOnlyFolder, hiddenNames }: Environment) =>
  new FolderExecutionEnv(native().files(id), {
    readOnlyFolder,
    hiddenNames,
    onChange: (paths) => native().filesChanged(id, paths),
  });

const ops: SwiftOps = {
  createModels: ({
    id,
    providers,
    scripted,
  }: {
    id: number;
    providers: SwiftProvider[];
    scripted?: ScriptedTurn[];
  }) => {
    const host = providerHost(id);
    const credentials = vaultCredentialStore(
      host,
      providers.map((provider) => provider.id),
    );

    catalogs.set(id, {
      providers,
      models: scripted
        ? scriptedModels(scripted, credentials)
        : providerModels(providers, credentials, host),
    });
  },

  availableModels: ({ id }: { id: number }) => {
    const { models, providers } = made(catalogs, id, "model catalog");

    return modelCatalog(models, providers);
  },

  model: ({ id, provider, model }: { id: number; provider: string; model: string }) => {
    const found = made(catalogs, id, "model catalog").models.getModel(provider, model);

    return found && catalogModel(found);
  },

  removeModels: ({ id }: { id: number }) => void catalogs.delete(id),

  createRegistry: ({ id }: { id: number }) => void registries.set(id, new SwiftRegistry(native())),

  install: ({ id, extension }: { id: number; extension: SwiftExtension | PiKitExtension }) =>
    made(registries, id, "registry").install(extension),

  uninstall: ({ id, name }: { id: number; name: string }) =>
    made(registries, id, "registry").uninstall(name),

  removeRegistry: ({ id }: { id: number }) => void registries.delete(id),

  openHarness: async (options: {
    id: number;
    models: number;
    registry: number;
    environment?: Environment;
    settings: SwiftSettings;
  }) => {
    const { ops } = await openHarness({
      database: new SqliteAdapter(native().database(options.id)),
      models: made(catalogs, options.models, "model catalog").models,
      registry: made(registries, options.registry, "registry"),
      env: options.environment && environment(options.environment),
      settings: options.settings,
    });

    harnesses.set(options.id, ops);
  },
};

function answer(text: string) {
  const { call, harness, op, args } = JSON.parse(text) as Question;

  if (call !== undefined) {
    return answerSwift(call, op, args);
  }

  const answers = harness === undefined ? ops : made(harnesses, harness, "harness");
  const operation = answers[op];

  if (!operation) {
    throw new Error(`There is no operation ${op}`);
  }

  if (harness !== undefined && op === "close") {
    harnesses.delete(harness);
  }

  return operation(args as never);
}

const succeeded = (value: unknown): Outcome => ({ ok: true, value: value ?? null });

const failed = (error: unknown): Outcome => ({
  ok: false,
  code:
    error instanceof ConversationBusy
      ? "busy"
      : error instanceof ConversationIdle
        ? "idle"
        : "failed",
  message: error instanceof Error ? error.message : String(error),
});

globalThis.piKit = {
  ask: async (question) => {
    try {
      return JSON.stringify(succeeded(await answer(question)));
    } catch (error) {
      return JSON.stringify(failed(error));
    }
  },

  run: (question) => {
    try {
      return JSON.stringify(succeeded(answer(question)));
    } catch (error) {
      return JSON.stringify(failed(error));
    }
  },
};
