import {
  defineDoc,
  defineSignal,
  type ConversationDocToken,
  type SignalToken,
} from "@earendil-works/pi-durable";
import { unknown } from "@earendil-works/pi-schema";
import type { JsonValue, SwiftDocument } from "../wire";

type Stored = { value: JsonValue };

// Pi types a token by its scope. These are only known at run time, so all pass as one kind.
const documents = new Map<string, ConversationDocToken<Stored>>();
const signals = new Map<string, SignalToken<unknown>>();

/** The Pi document of a value the app keeps with its conversations. */
export function documentToken({ name, scope, initial, copiedToForks }: SwiftDocument) {
  const id = `${scope}/${name}`;
  let token = documents.get(id);

  if (!token) {
    const common = {
      kind: `app.${name}`,
      version: 1,
      initial: (): Stored => ({ value: structuredClone(initial) }),
      checkpointWhen: () => false,
    };

    token = (scope === "conversation"
      ? defineDoc<Stored>({
          ...common,
          scope,
          history: "latest",
          fork: copiedToForks ? "current" : "initial",
        })
      : scope === "task"
        ? defineDoc<Stored>({ ...common, scope })
        : defineDoc<Stored>({
            ...common,
            scope,
          })) as unknown as ConversationDocToken<Stored>;

    documents.set(id, token);
  }

  return token;
}

/** Swift checks a signal's value when it reads it, so any JSON is accepted here. */
export function signalToken(name: string) {
  let token = signals.get(name);

  if (!token) {
    token = defineSignal({ name, version: 1, schema: unknown() }) as SignalToken<unknown>;
    signals.set(name, token);
  }

  return token;
}

/** The tasks and conversations a tool or task started, by the app's key, so running it again finds them. */
export const StartedWork = defineDoc<{
  tasks: Record<string, number>;
  conversations: Record<string, number>;
}>({
  kind: "pikit.started-work",
  version: 1,
  scope: "task",
  checkpointWhen: () => false,

  initial: () => ({ tasks: {}, conversations: {} }),
});
