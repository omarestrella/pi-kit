import {
  defineTool,
  type JsonObject,
  type ToolExecutionApi,
  type ToolExecutionResult,
  type ToolPark,
  type ToolRegistration,
} from "@earendil-works/pi-durable";
import type { Context } from "@earendil-works/chord/context";
import type { SwiftContexts } from "../runtime/swift-context";
import type { Content, SwiftPark, SwiftTool, SwiftToolResult } from "../wire";

const isObject = (value: unknown): value is JsonObject =>
  typeof value === "object" && value !== null && !Array.isArray(value);

/** What Swift sees of a tool's details: its own, or Pi's when a tool of Pi's made them. */
export const swiftDetails = (details: unknown) =>
  isObject(details) && "swift" in details ? details.swift : details;

const isError = (diagnostic: { severity: string }) => diagnostic.severity === "error";

/** A result as Swift sees it: what went wrong is part of the content. */
export function toSwift(
  result: ToolExecutionResult | ToolPark,
  retainedOutput = "",
): SwiftToolResult {
  if (result.kind) {
    return { content: [], isError: false, endsRun: false, park: result as SwiftPark };
  }

  const errors = (result.diagnostics ?? []).filter(isError);
  const retained: Content[] = retainedOutput ? [{ type: "text", text: retainedOutput }] : [];

  return {
    content: [
      ...((result.output as Content[] | undefined) ?? retained),
      ...errors.map(({ message }) => ({ type: "text" as const, text: message })),
    ],
    isError: result.isError === true,
    ...(isObject(result.details) && result.details.swift !== undefined
      ? { details: result.details.swift }
      : {}),
    endsRun: result.control?.terminate === true,
    ...(result.structuredOutput === undefined ? {} : { structured: result.structuredOutput }),
    ...(result.control?.handoff === undefined ? {} : { handoff: result.control.handoff }),
    ...(result.control?.addTools ? { loadsTools: [...result.control.addTools] } : {}),
  };
}

/** `result` with what Swift put in its place. Its errors go, since Swift's content now says them. */
export function fromSwift(
  result: ToolExecutionResult,
  changed: SwiftToolResult,
): ToolExecutionResult {
  return {
    ...result,
    output: changed.content,
    isError: changed.isError,
    diagnostics: (result.diagnostics ?? []).filter((diagnostic) => !isError(diagnostic)),
    control: {
      ...(changed.endsRun ? { terminate: true } : {}),
      ...(changed.handoff === undefined ? {} : { handoff: changed.handoff }),
      ...(changed.loadsTools?.length ? { addTools: changed.loadsTools } : {}),
    },
    ...(changed.structured === undefined ? {} : { structuredOutput: changed.structured }),
    ...(changed.details === undefined
      ? {}
      : {
          details: { ...(isObject(result.details) ? result.details : {}), swift: changed.details },
        }),
  };
}

/** What a tool's Swift code can ask while it runs. */
export function runningToolOps(
  contexts: SwiftContexts,
  api: ToolExecutionApi,
  context: Context,
  rerunsAfterRestart: boolean,
) {
  return {
    ...contexts.workOps(
      api,
      async (change) => {
        await api.commit(change, context);
      },
      context,
      !rerunsAfterRestart,
    ),
    ...contexts.toolOps(api, context),
  };
}

export const toolCallDetails = (api: ToolExecutionApi) => ({
  callID: api.callId,
  wake: api.wake,
  checkpoint: api.checkpoint,
});

/** Tools the app defined in Swift, as Pi tools. Pi checks their arguments against the schema. */
export function swiftTools(
  contexts: SwiftContexts,
  tools: readonly SwiftTool[],
): ToolRegistration[] {
  return tools.map((tool) => {
    const call = <Reply>(handler: string, args: unknown, api: ToolExecutionApi, context: Context) =>
      contexts.call<Reply>(handler, api, context, {
        event: args,
        details: toolCallDetails(api),
        ops: runningToolOps(contexts, api, context, tool.rerunsAfterRestart),
      });

    return defineTool({
      name: tool.name,
      description: tool.description,
      parameters: tool.parameters as never,
      replay: tool.rerunsAfterRestart ? "safe" : "unsafe",
      callers: tool.callers,
      ...(tool.runsAlone ? { executionMode: "sequential" as const } : {}),
      ...(tool.isDeferred ? { deferred: true as const } : {}),
      ...(tool.outputLimits ? { outputLimits: tool.outputLimits } : {}),
      ...(tool.resultSchema ? { structuredOutputSchema: tool.resultSchema } : {}),
      execute: async (args, api, context) => {
        const result = await call<SwiftToolResult>(tool.handler, args, api, context);

        if (result.park) {
          return result.park as ToolPark;
        }

        const { output, ...rest } = fromSwift({}, result);

        // Without content, the output the tool streamed is its result.
        return result.content.length ? { output, ...rest } : rest;
      },
      cancel: async (args, api, context) => {
        await call(tool.cancel, args, api, context);
      },
    }) as ToolRegistration;
  });
}
