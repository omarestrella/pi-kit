import {
  getSupportedThinkingLevels,
  type Api,
  type Model,
  type Models,
} from "@earendil-works/pi-ai";
import type { SwiftProvider } from "../wire";

/** One chat model the app can offer. */
export type CatalogModel = {
  provider: string;
  id: string;
  name: string;
  /** The reasoning levels the model accepts, in the app's terms (`none` is off). */
  reasoning: string[];
  images: boolean;
  contextWindow: number;
};

export const catalogModel = (model: Model<Api>): CatalogModel => ({
  provider: model.provider,
  id: model.id,
  name: model.name,
  reasoning: getSupportedThinkingLevels(model).map((level) => (level === "off" ? "none" : level)),
  images: model.input.includes("image"),
  contextWindow: model.contextWindow,
});

/** The chat models of every provider that is ready to use, in the order the app gave them. */
export async function modelCatalog(
  models: Models,
  providers: readonly SwiftProvider[],
): Promise<CatalogModel[]> {
  const available = await models.getAvailable();
  const order = (id: string) => providers.findIndex((provider) => provider.id === id);

  return available.map(catalogModel).sort((a, b) => order(a.provider) - order(b.provider));
}
