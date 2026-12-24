import {
  createModels,
  type Credential,
  type CredentialStore,
  type Model,
  type OAuthCredential,
  type Provider,
} from "@earendil-works/pi-ai";
import { anthropicMessagesApi } from "@earendil-works/pi-ai/api/anthropic-messages.lazy";
import { openAICompletionsApi } from "@earendil-works/pi-ai/api/openai-completions.lazy";
import { openAIResponsesApi } from "@earendil-works/pi-ai/api/openai-responses.lazy";
import { createProvider } from "@earendil-works/pi-ai/models";
import { anthropicProvider } from "@earendil-works/pi-ai/providers/anthropic";
import { openaiProvider } from "@earendil-works/pi-ai/providers/openai";
import { openrouterProvider } from "@earendil-works/pi-ai/providers/openrouter";
import type { ProviderApi, SwiftCustomProvider, SwiftModel, SwiftProvider } from "../wire";
import type { CredentialVault } from "./credentials";

/** The app's side of the providers: their credentials, and the models of those it describes. */
export type ProviderHost = CredentialVault & {
  /** The models a provider has now, as `SwiftModel[]` in JSON. */
  models(providerId: string): string;
};

const builtIn: Record<string, () => Provider> = {
  openai: openaiProvider,
  anthropic: anthropicProvider,
  openrouter: openrouterProvider,
};

const apis: Record<ProviderApi, () => ReturnType<typeof openAIResponsesApi>> = {
  "openai-responses": openAIResponsesApi,
  "openai-completions": openAICompletionsApi,
  "anthropic-messages": anthropicMessagesApi,
};

const levels = ["minimal", "low", "medium", "high", "xhigh", "max"] as const;

function chatModel(provider: SwiftCustomProvider, model: SwiftModel): Model<ProviderApi> {
  const { reasoning, images, cost, compat, ...rest } = model;

  return {
    ...rest,
    api: provider.api,
    provider: provider.id,
    baseUrl: provider.baseUrl,
    ...(provider.headers ? { headers: provider.headers } : {}),
    reasoning: reasoning.some((level) => level !== "none"),
    // `null` marks a level the model lacks.
    thinkingLevelMap: {
      ...(reasoning.includes("none") ? {} : { off: null }),
      ...Object.fromEntries(
        levels.map((level) => [level, reasoning.includes(level) ? level : null]),
      ),
    },
    input: images ? ["text", "image"] : ["text"],
    cost: cost ?? { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    ...(compat ? { compat: compat as Model<ProviderApi>["compat"] } : {}),
  };
}

function customProvider(definition: SwiftCustomProvider, host: ProviderHost): Provider {
  const { id, name, baseUrl, api } = definition;
  const provider = createProvider({
    id,
    name,
    baseUrl,
    auth: definition.needsCredential
      ? {
          apiKey: {
            name,
            resolve: async ({ credential }) =>
              credential?.key ? { auth: { apiKey: credential.key } } : undefined,
          },
          oauth: {
            name,
            login: async () => {
              throw new Error(`The app signs in to ${name}`);
            },
            refresh: async () => JSON.parse(await host.refresh(id)) as OAuthCredential,
            toAuth: async (credential) => ({ apiKey: credential.access }),
          },
        }
      : // The model clients send no request without a key, so this is one the server ignores.
        { apiKey: { name, resolve: async () => ({ auth: { apiKey: "unused" } }) } },
    models: [],
    api: apis[api](),
  });

  // Asked each time, since the app's list can change while the agent is open.
  const models = () =>
    (JSON.parse(host.models(id)) as SwiftModel[]).map((model) => chatModel(definition, model));

  return { ...provider, getModels: models, getAllModels: models };
}

/** The models of the providers the app chose. */
export function providerModels(
  providers: readonly SwiftProvider[],
  credentials: CredentialStore,
  host: ProviderHost,
) {
  const models = createModels({ credentials });

  for (const provider of providers) {
    if (models.getProvider(provider.id)) {
      throw new Error(`There is already a provider named ${provider.id}`);
    }

    if (!provider.builtIn) {
      models.setProvider(customProvider(provider, host));
      continue;
    }

    const create = builtIn[provider.id];

    if (!create) {
      throw new Error(`Pi has no provider named ${provider.id}`);
    }

    models.setProvider(create());
  }

  return models;
}

/** Whether a prompt can be sent to a provider: it has a credential, or needs none. */
export const isConnected = (
  providers: readonly SwiftProvider[],
  providerId: string,
  credential: Credential | undefined,
) =>
  credential !== undefined ||
  providers.some(
    (provider) => provider.id === providerId && !provider.builtIn && !provider.needsCredential,
  );
