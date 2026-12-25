// Installs the web platform the modules after it use as they load.
import "./platform";
import { createModels, type CredentialStore } from "@earendil-works/pi-ai";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxText,
  fauxToolCall,
} from "@earendil-works/pi-ai/providers/faux";
import type { SwiftExtension, SwiftProvider, SwiftSettings, SwiftTool } from "./wire";
import { Agent } from "./agent";
import type { ReadOnlyFolder } from "./host/folder-env";
import { native } from "./host/native";
import { answerSwift } from "./host/swift-call";
import { SqliteAdapter } from "./host/sqlite";
import { modelCatalog } from "./models/catalog";
import { vaultCredentialStore } from "./models/credentials";
import { providerModels, type ProviderHost } from "./models/providers";
import { AgentError, type SubmitInput } from "./runtime/conversations";

declare global {
  // eslint-disable-next-line no-var
  var piKit: PiKitEntry;
}

export type Command =
  | { type: "submit"; input: SubmitInput }
  | { type: "abort"; conversationId: string; submissionId?: number }
  | { type: "cancelTask"; conversationId: string; taskId: number }
  | { type: "watch"; conversationId: string }
  | { type: "unwatch"; conversationId: string }
  | { type: "conversations" }
  | { type: "archive"; conversationId: string; archived: boolean }
  | { type: "install"; extension: SwiftExtension }
  | { type: "uninstall"; name: string }
  | { type: "settings"; settings: SwiftSettings }
  | { type: "resume" }
  | { type: "waitForIdle" }
  | { type: "close" };

type Outcome = { ok: true; value: unknown } | { ok: false; code: string; message: string };

type OpenOptions = {
  instructions: string;
  providers: SwiftProvider[];
  hasFileTools: boolean;
  tools: SwiftTool[];
  extensions: SwiftExtension[];
  settings: SwiftSettings;
  readOnlyFolder?: ReadOnlyFolder;
  hiddenNames: string[];
  resumesWork: boolean;
  /**
   * For tests: replaces every provider with one model, `scripted/model`, that
   * answers with the given turns in order.
   */
  scripted?: ScriptedTurn[];
};

export type PiKitEntry = {
  /** Opens the agent. `options` is `OpenOptions` as JSON. */
  open(options: string): Promise<string>;
  /** Runs one command, given as JSON; resolves to a JSON outcome. */
  handle(command: string): Promise<string>;
  /**
   * Answers a question of Swift code, given as JSON: in `call`, one Pi made to
   * it, or outside of any. It starts at once, so questions keep their order.
   */
  ask(question: string): Promise<string>;
  /**
   * The chat models of every provider that is ready to use, as a JSON outcome.
   * `options` has the `providers`. Works without opening the agent.
   */
  models(options: string): Promise<string>;
};

let agent: Agent | undefined;

/** One scripted model turn: text, tool calls, or both. */
type ScriptedTurn = {
  text?: string;
  toolCalls?: { name: string; arguments: Record<string, unknown> }[];
};

function scriptedModels(turns: ScriptedTurn[]) {
  const faux = fauxProvider({ provider: "scripted", models: [{ id: "model" }] });
  faux.setResponses(
    turns.map((turn) =>
      fauxAssistantMessage(
        [
          ...(turn.text ? [fauxText(turn.text)] : []),
          ...(turn.toolCalls ?? []).map((call) => fauxToolCall(call.name, call.arguments as never)),
        ],
        { stopReason: turn.toolCalls?.length ? "toolUse" : "stop" },
      ),
    ),
  );

  return (credentials: CredentialStore) => {
    const models = createModels({ credentials });
    models.setProvider(faux.provider);

    return models;
  };
}

const outcome = async (work: () => Promise<unknown>): Promise<string> => {
  let result: Outcome;

  try {
    result = { ok: true, value: (await work()) ?? null };
  } catch (error) {
    result = {
      ok: false,
      code: error instanceof AgentError ? error.code : "failed",
      message: error instanceof Error ? error.message : String(error),
    };
  }

  return JSON.stringify(result);
};

const providerHost = (): ProviderHost => {
  const bridge = native();

  return {
    read: (providerId: string) => bridge.credential(providerId),
    save: (providerId: string, credential: string | null) =>
      bridge.saveCredential(providerId, credential),
    refresh: (providerId: string) => bridge.refreshCredential(providerId),
    models: (providerId: string) => bridge.providerModels(providerId),
  };
};

globalThis.piKit = {
  open: (text) =>
    outcome(async () => {
      if (agent) {
        throw new Error("The agent is already open");
      }

      const { scripted, ...options } = JSON.parse(text) as OpenOptions;
      const bridge = native();

      agent = await Agent.open({
        ...options,
        database: new SqliteAdapter(bridge.database),
        native: bridge,
        host: providerHost(),
        transcript: (update) => bridge.transcript(JSON.stringify(update)),
        filesChanged: (paths) => bridge.filesChanged(paths),
        models: scripted ? scriptedModels(scripted) : undefined,
      });
    }),

  handle: (text) =>
    outcome(async () => {
      if (!agent) {
        throw new Error("The agent is not open");
      }

      const command = JSON.parse(text) as Command;

      switch (command.type) {
        case "submit":
          return agent.submit(command.input);
        case "abort":
          return agent.conversations.abort(command.conversationId, command.submissionId);
        case "cancelTask":
          return agent.conversations.cancelTask(command.conversationId, command.taskId);
        case "watch":
          return agent.watch(command.conversationId);
        case "unwatch":
          return agent.unwatch(command.conversationId);
        case "conversations":
          return agent.conversations.appConversations();
        case "archive":
          return agent.conversations.archive(command.conversationId, command.archived);
        case "install":
          return agent.install(command.extension);
        case "uninstall":
          return agent.uninstall(command.name);
        case "settings":
          return agent.changeSettings(command.settings);
        case "resume":
          return agent.resume();
        case "waitForIdle":
          return agent.waitForIdle();
        case "close": {
          const closing = agent;
          agent = undefined;

          return closing.close();
        }
      }
    }),

  ask: (text) =>
    outcome(async () => {
      const { call, op, args } = JSON.parse(text) as { call?: string; op: string; args: unknown };

      if (call !== undefined) {
        return answerSwift(call, op, args);
      }

      if (!agent) {
        throw new Error("The agent is not open");
      }

      return agent.ask(op, args);
    }),

  models: (text) =>
    outcome(async () => {
      const { providers } = JSON.parse(text) as Pick<OpenOptions, "providers">;
      const host = providerHost();
      const credentials = vaultCredentialStore(
        host,
        providers.map(({ id }) => id),
      );

      return modelCatalog(providerModels(providers, credentials, host), providers);
    }),
};
