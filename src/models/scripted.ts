import { createModels, type CredentialStore } from "@earendil-works/pi-ai";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxText,
  fauxToolCall,
} from "@earendil-works/pi-ai/providers/faux";

/** One turn of a scripted model: text, tool calls, or both. */
export type ScriptedTurn = {
  text?: string;
  toolCalls?: { name: string; arguments: Record<string, unknown> }[];
};

/** For tests: one model, `scripted/model`, that answers with the given turns in order. */
export function scriptedModels(turns: readonly ScriptedTurn[], credentials: CredentialStore) {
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

  const models = createModels({ credentials });
  models.setProvider(faux.provider);

  return models;
}
