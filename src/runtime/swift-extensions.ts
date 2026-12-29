import type { Context } from "@earendil-works/chord/context";
import type { AssistantMessage } from "@earendil-works/pi-ai";
import {
  CompactionTask,
  GenerationTask,
  ToolTask,
  defineExtension,
  hook,
  hookTask,
  section,
  wrapSection,
  wrapTool,
  type Extension,
  type HookApi,
  type HookRegistration,
  type JsonObject,
  type RunSummary,
  type ToolExecutionResult,
  type ToolHookCall,
  type ToolPark,
  type ToolRegistration,
} from "@earendil-works/pi-durable";
import {
  fromSwift,
  runningToolOps,
  swiftTools,
  toSwift,
  toolCallDetails,
} from "../tools/swift-tools";
import type {
  SwiftExtension,
  SwiftHookKind,
  SwiftSleep,
  SwiftTaskRequest,
  SwiftToolResult,
  SwiftWrap,
} from "../wire";
import { messageText, type SwiftContexts } from "./swift-context";
import { swiftTask } from "./swift-tasks";

const response = (message: AssistantMessage) => ({ text: messageText(message), message });

const toolCall = ({ id, name, arguments: args, parent }: ToolHookCall) => ({
  id,
  name,
  arguments: args,
  parentID: parent?.callId,
});

const run = ({ reason, first, answer, last }: RunSummary) => ({
  reason,
  firstEntry: first,
  answerEntry: answer,
  lastEntry: last,
});

/** Each hook Pi asks, as a call to the Swift function `handler`. */
function hookBuilders(
  contexts: SwiftContexts,
): Record<SwiftHookKind, (handler: string) => HookRegistration> {
  const ask = <Reply>(handler: string, api: HookApi, context: Context, event: unknown) =>
    contexts.call<Reply>(handler, api, context, { event, ops: contexts.taskOps(api, context) });

  const requested = (tasks: readonly SwiftTaskRequest[]) =>
    tasks.map(({ task, input }) => hookTask(contexts.task(task), input));

  const askForTasks = async (handler: string, api: HookApi, context: Context, event: unknown) => {
    const tasks = await ask<SwiftTaskRequest[]>(handler, api, context, event);

    return tasks.length ? { tasks: requested(tasks) } : undefined;
  };

  return {
    beforeTool: (handler) =>
      hook(ToolTask, {
        beforeTool: (call, api, context) =>
          ask<{ arguments?: JsonObject; block?: string; sleep?: SwiftSleep }>(
            handler,
            api,
            context,
            toolCall(call),
          ),
      }),

    afterTool: (handler) =>
      hook(ToolTask, {
        afterTool: async (call, result, api, context) => {
          const event = { ...toolCall(call), result: toSwift(result) };
          const changed = await ask<SwiftToolResult | null>(handler, api, context, event);

          return changed ? fromSwift(result, changed) : undefined;
        },
      }),

    beforeRequest: (handler) =>
      hook(GenerationTask, {
        beforeRequest: async ({ messages }, api, context) => {
          const changed = await ask<typeof messages | null>(handler, api, context, { messages });

          return changed ? { messages: changed } : undefined;
        },
      }),

    beforeProviderRequest: (handler) =>
      hook(GenerationTask, {
        beforeProviderRequest: async ({ model, payload }, api, context) => {
          const body = await ask<unknown>(handler, api, context, {
            provider: model.provider,
            modelID: model.id,
            api: model.api,
            body: payload,
          });

          return body === null ? undefined : { payload: body };
        },
      }),

    afterResponse: (handler) =>
      hook(GenerationTask, {
        afterResponse: (message, api, context) => ask(handler, api, context, response(message)),
      }),

    onYield: (handler) =>
      hook(GenerationTask, {
        onYield: async (message, api, context) => {
          const next = await ask<{ continue?: string; tasks?: SwiftTaskRequest[] }>(
            handler,
            api,
            context,
            response(message),
          );

          if (next.continue !== undefined) {
            return { kind: "continue", continue: next.continue };
          }

          return next.tasks?.length ? { kind: "tasks", tasks: requested(next.tasks) } : undefined;
        },
      }),

    afterTools: (handler) =>
      hook(GenerationTask, {
        afterTools: (callsEntry, resultEntries, api, context) =>
          askForTasks(handler, api, context, { callsEntry, resultEntries }),
      }),

    afterRun: (handler) =>
      hook(GenerationTask, {
        afterRun: (end, api, context) => askForTasks(handler, api, context, run(end)),
      }),

    onRunEnd: (handler) =>
      hook(GenerationTask, {
        onRunEnd: async (end, api, context) => {
          const conversation = await contexts.conversation(api.conversationId, context);

          await contexts.call(handler, api, context, {
            event:
              end.kind === "answered"
                ? {
                    outcome: "answered",
                    ...run(end),
                    answer: await contexts.answerText(conversation, end.answer, context),
                    detail: end.cut,
                  }
                : {
                    outcome:
                      end.reason === "aborted" || end.reason === "reset" ? "stopped" : "failed",
                    reason: end.reason,
                    detail: end.detail,
                    firstEntry: end.first,
                    lastEntry: end.last,
                  },
          });
        },
      }),

    beforeCompact: (handler) =>
      hook(CompactionTask, {
        beforeCompact: async ({ reason, messages, instructions }, api, context) => {
          const decision = await ask<
            { kind: "decline" } | { kind: "summary"; summary: string } | { kind?: undefined }
          >(handler, api, context, { reason, messages, instructions });

          return decision.kind ? decision : undefined;
        },
      }),
  };
}

function swiftWrap(contexts: SwiftContexts, { kind, target, handler }: SwiftWrap) {
  if (kind === "section") {
    return wrapSection(target, (base) => ({
      ...base,
      render: async (input, context) => {
        const text = (await base.render(input, context)) ?? null;

        return (
          (await contexts.call<string | null>(handler, input, context, { event: { text } })) ??
          undefined
        );
      },
    }));
  }

  return wrapTool({ name: target } as ToolRegistration, (base) => ({
    ...base,
    execute: async (args, api, context) => {
      let last: ToolExecutionResult | ToolPark = {};

      const result = await contexts.call<SwiftToolResult>(handler, api, context, {
        event: { id: api.callId, name: base.name, arguments: args },
        details: toolCallDetails(api),
        ops: {
          ...runningToolOps(contexts, api, context, base.replay === "safe"),
          runBase: async (changed: { arguments?: JsonObject }) => {
            last = await base.execute(changed.arguments ?? args, api, context);

            return toSwift(last, api.retainedOutput().text);
          },
        },
      });

      if (result.park) {
        // Pi only accepts the wrapped tool's own park, unchanged.
        return last.kind ? last : (result.park as ToolPark);
      }

      return fromSwift(last.kind ? {} : (last as ToolExecutionResult), result);
    },
  }));
}

/** An extension the app defined in Swift, as a Pi extension. Pi only asks the hooks that are there. */
export function swiftExtension(contexts: SwiftContexts, extension: SwiftExtension): Extension {
  const hooks = hookBuilders(contexts);

  return defineExtension({
    name: extension.name,
    tools: swiftTools(contexts, extension.tools),
    sections: extension.sections.map(({ name, handler, isTagged }) =>
      section(
        name,
        async ({ conversationId }, context) =>
          (await contexts.call<string | null>(handler, { conversationId }, context)) ?? undefined,
        isTagged ? undefined : { tag: false },
      ),
    ),
    hooks: extension.hooks.map(({ kind, handler }) => hooks[kind](handler)),
    wraps: extension.wraps.map((wrap) => swiftWrap(contexts, wrap)),
    tasks: extension.tasks.map((task) => swiftTask(contexts, task)),
  });
}
