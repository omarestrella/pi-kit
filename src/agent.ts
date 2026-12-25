import type { SqliteDatabase } from "@earendil-works/chord/sqlite";
import type { CredentialStore, Models } from "@earendil-works/pi-ai";
import {
  Harness,
  createRegistry,
  defineExtension,
  section,
  type HarnessSettings,
  type Registry,
  type ToolRegistration,
} from "@earendil-works/pi-durable";
import { SqliteStorage } from "@earendil-works/pi-durable/storage/sqlite";
import { createToolSearchExtension } from "@earendil-works/pi-durable/tool-search";
import type {
  SwiftExtension,
  SwiftProvider,
  SwiftSettings,
  SwiftTool,
  TranscriptUpdate,
} from "./wire";
import type { PiKitNative } from "./host/native";
import { FolderExecutionEnv, type ReadOnlyFolder } from "./host/folder-env";
import { vaultCredentialStore } from "./models/credentials";
import { isConnected, providerModels, type ProviderHost } from "./models/providers";
import { appOps } from "./runtime/app-ops";
import { ConversationFeeds } from "./runtime/conversation-feeds";
import { Conversations, type SubmitInput } from "./runtime/conversations";
import { piContext } from "./runtime/pi-context";
import { SwiftContexts, baseExtensions } from "./runtime/swift-context";
import { swiftExtension } from "./runtime/swift-extensions";
import { builtInToolLabels } from "./runtime/transcript-rows";
import { fileTools } from "./tools/file-tools";
import { swiftTools } from "./tools/swift-tools";

export type AgentOptions = {
  database: SqliteDatabase;
  native: Pick<PiKitNative, "files" | "runHandler" | "cancelCall">;
  /** Where models come from, in the order the app lists them. */
  providers: readonly SwiftProvider[];
  host: ProviderHost;
  /** The system prompt. */
  instructions: string;
  /** Whether the model gets the tools that read and change the folder. */
  hasFileTools: boolean;
  tools: readonly SwiftTool[];
  extensions: readonly SwiftExtension[];
  settings?: SwiftSettings;
  readOnlyFolder?: ReadOnlyFolder;
  hiddenNames?: readonly string[];
  /** Whether opening picks up unfinished work, which is the default. Otherwise `resume` does. */
  resumesWork?: boolean;
  /** Receives every change to a watched conversation's transcript. */
  transcript(update: TranscriptUpdate): void;
  /** Receives the relative paths each agent edit touched. */
  filesChanged?(paths: string[]): void;
  /** Overrides the provider catalog; tests pass a faux provider. */
  models?: (credentials: CredentialStore) => Models;
};

/** The model finds deferred tools by searching, so the first one brings the search. */
function installToolSearch(registry: Registry, tools: readonly SwiftTool[]) {
  if (tools.some((tool) => tool.isDeferred) && !registry.snapshot().extension("tool-search")) {
    registry.install(createToolSearchExtension());
  }
}

const harnessSettings = (settings: SwiftSettings): HarnessSettings => ({
  ...settings,
  contextRetentionMs: 0,
  documentRetentionMs: 0,
  progress: { partialIntervalMs: 250, outputIntervalMs: 250 },
});

/**
 * One Pi agent working in one folder, in the app's own JavaScript runtime.
 * Conversations, tasks and transcripts live in its SQLite database; the agent
 * edits the folder in place.
 */
export class Agent {
  private constructor(
    readonly harness: Harness,
    readonly conversations: Conversations,
    readonly feeds: ConversationFeeds,
    private readonly database: SqliteDatabase,
    private readonly registry: Registry,
    private readonly contexts: SwiftContexts,
    private readonly labels: Record<string, string>,
    private readonly app: ReturnType<typeof appOps>,
    private settings: { current: SwiftSettings },
  ) {}

  static async open(options: AgentOptions) {
    const env = new FolderExecutionEnv(options.native.files, {
      readOnlyFolder: options.readOnlyFolder,
      hiddenNames: options.hiddenNames,
      onChange: options.filesChanged,
    });

    const registry = createRegistry();
    const contexts = new SwiftContexts(options.native, registry);

    const tools = [
      ...(options.hasFileTools ? fileTools(env) : []),
      ...swiftTools(contexts, options.tools),
    ] as ToolRegistration[];

    registry.install(
      defineExtension({
        name: "app",
        tools,
        sections: [section("identity", () => options.instructions, { tag: false })],
      }),
    );

    for (const extension of options.extensions) {
      // Pi would replace the installed one.
      if (registry.snapshot().extension(extension.name)) {
        throw new Error(`There is already an extension named ${extension.name}`);
      }

      registry.install(swiftExtension(contexts, extension));
    }

    const swiftDefined = [
      ...options.tools,
      ...options.extensions.flatMap((extension) => extension.tools),
    ];

    installToolSearch(registry, swiftDefined);

    const { providers, host } = options;
    const credentials = vaultCredentialStore(
      host,
      providers.map(({ id }) => id),
    );

    const models = options.models?.(credentials) ?? providerModels(providers, credentials, host);
    const storage = await SqliteStorage.open(options.database);
    const settings = { current: options.settings ?? {} };
    const harness = await Harness.open(
      storage,
      {
        models,
        registry: registry as never,
        env: () => env,
        onReport: (report) => {
          const extension = "extension" in report ? ` in ${report.extension}` : "";
          console.error(`${report.kind}${extension}:`, report.error);
        },
        settings: () => harnessSettings(settings.current),
      },
      piContext,
    );

    contexts.harness = harness;

    const labels: Record<string, string> = {
      ...builtInToolLabels,
      ...Object.fromEntries(swiftDefined.map((tool) => [tool.name, tool.label])),
    };

    const conversations = new Conversations(
      harness,
      storage,
      models,
      async (provider) => isConnected(providers, provider, await credentials.read(provider)),
      labels,
    );

    const feeds = new ConversationFeeds(
      (conversationId) => conversations.watch(conversationId),
      (conversationId, beforeEntryId) => conversations.rowsBefore(conversationId, beforeEntryId),
      options.transcript,
      labels,
    );

    // Picks up work the app was in the middle of when it last closed.
    if (options.resumesWork !== false) {
      harness.resume();
    }

    return new Agent(
      harness,
      conversations,
      feeds,
      options.database,
      registry,
      contexts,
      labels,
      appOps(contexts, conversations),
      settings,
    );
  }

  /** Answers what the app asks outside of any call Pi made to it. */
  async ask(op: string, args: unknown) {
    const answer = this.app.ops[op];

    if (!answer) {
      throw new Error(`There is no operation ${op}`);
    }

    return answer(args as never);
  }

  /** Adds an extension, or replaces the one with its name. Its code runs from the next step on. */
  install(extension: SwiftExtension) {
    if (baseExtensions.includes(extension.name)) {
      throw new Error(`There is already an extension named ${extension.name}`);
    }

    this.registry.install(swiftExtension(this.contexts, extension));
    installToolSearch(this.registry, extension.tools);

    for (const tool of extension.tools) {
      this.labels[tool.name] = tool.label;
    }
  }

  /** Its tools keep their labels, which the rows of finished calls still show. */
  uninstall(name: string) {
    if (!baseExtensions.includes(name)) {
      this.registry.uninstall({ name });
    }
  }

  changeSettings(settings: SwiftSettings) {
    this.settings.current = settings;
  }

  submit(input: SubmitInput) {
    return this.conversations.submit(input);
  }

  /** Sends the whole transcript now, then every change. */
  watch(conversationId: string) {
    return this.feeds.watch(conversationId);
  }

  unwatch(conversationId: string) {
    return this.feeds.release(conversationId);
  }

  resume() {
    this.harness.resume();
  }

  waitForIdle() {
    return this.harness.waitForIdle(piContext);
  }

  async close() {
    await this.app.close();
    await this.feeds.close();
    await this.harness.close(piContext);
    await this.database.close();
  }
}
