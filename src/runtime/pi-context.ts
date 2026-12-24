import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import type { Harness } from "@earendil-works/pi-durable";

export const piContext = {
  abortSignal: undefined,
  telemetry: BACKGROUND_CONTEXT.telemetry,
  value: () => undefined,
  toString: () => "PiKit operation",
} satisfies Parameters<Harness["root"]>[0];

export type PiContext = typeof piContext;
