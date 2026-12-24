import { defineTask, type NextTaskState, type TaskId } from "@earendil-works/pi-durable";
import type { SwiftTask, SwiftTaskProgress } from "../wire";
import type { JsonValue } from "./documents";
import type { SwiftContexts } from "./swift-context";

/** `step` is Swift's own state. A new task has none, and Swift makes the first from the input. */
type Checkpoint = { phase: "run"; step?: JsonValue };

type Next = NextTaskState<Checkpoint, JsonValue>;

function nextState(progress: SwiftTaskProgress): Next {
  switch (progress.kind) {
    case "done":
      return {
        status: "terminal",
        outcome: { status: "completed", result: progress.output ?? null },
      };
    case "failed":
      return {
        status: "terminal",
        outcome: { status: "failed", error: { message: progress.message } },
      };
  }

  const checkpoint: Checkpoint = { phase: "run", step: progress.step };

  switch (progress.kind) {
    case "next":
      return { status: "running", checkpoint };
    case "sleep":
      return {
        status: "sleeping",
        checkpoint,
        ...(progress.until === undefined ? {} : { until: progress.until }),
        ...(progress.signals?.length ? { signals: progress.signals } : {}),
      };
    case "wait":
      return {
        status: "waiting",
        checkpoint,
        on: progress.on as TaskId[],
        policy: progress.policy,
      };
  }
}

/** A task the app defined in Swift, as a Pi task that runs one Swift step at a time. */
export function swiftTask(contexts: SwiftContexts, { name, handler, stopped }: SwiftTask) {
  return defineTask<JsonValue, Checkpoint, JsonValue>({
    name,
    version: 1,
    initial: () => ({ phase: "run" }),

    phases: {
      run: async (task, runtime, context) => {
        let progress: SwiftTaskProgress;

        try {
          progress = await contexts.call<SwiftTaskProgress>(handler, runtime, context, {
            event: { input: task.input, step: task.state.checkpoint.step },
            details: { wake: task.state.wake },
            ops: {
              ...contexts.workOps(
                runtime,
                (change) =>
                  runtime.commit(async (tx) => {
                    await change(tx);

                    return undefined;
                  }, context),
                context,
              ),
              ...contexts.taskOps(runtime, context),
            },
          });
        } catch (error) {
          if (runtime.signal.aborted) {
            throw error;
          }

          runtime.report(error);
          progress = {
            kind: "failed",
            message: error instanceof Error ? error.message : String(error),
          };
        }

        await runtime.commit(() => nextState(progress), context);
      },
    },

    abort: async (task, runtime, context) => {
      try {
        await contexts.call(stopped, runtime, context, {
          event: { input: task.input, step: task.state.checkpoint.step },
          ops: contexts.taskOps(runtime, context),
        });
      } catch (error) {
        if (runtime.signal.aborted) {
          throw error;
        }

        runtime.report(error);
      }

      await runtime.commit(() => ({ status: "terminal", outcome: { status: "aborted" } }), context);
    },
  });
}
