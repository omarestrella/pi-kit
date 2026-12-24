import type { PiKitNative } from "./native";

/** What Swift may ask Pi during one call, by name. Arguments and answers are JSON. */
export type SwiftOps = Record<string, (args: never) => unknown>;

let calls = 0;
const open = new Map<string, SwiftOps>();

/** Answers what Swift asks during the call `callId`. Fails once the call has ended. */
export async function answerSwift(callId: string, op: string, args: unknown): Promise<unknown> {
  const answer = open.get(callId)?.[op];

  if (!answer) {
    throw new Error(
      open.has(callId) ? `${op} is not available here` : "The call this context belongs to ended",
    );
  }

  return answer(args as never);
}

export type SwiftCall = {
  /** What the Swift function is called with. */
  event?: unknown;
  /** Where the call comes from: its conversation, task and so on. */
  context?: object;
  ops?: SwiftOps;
  /** Aborting it cancels the Swift task and does not wait for it. */
  signal?: AbortSignal;
};

/** Calls a Swift function by its id. Rejects when the function throws. */
export function swiftCall<Reply>(
  native: Pick<PiKitNative, "runHandler" | "cancelCall">,
  handler: string,
  { event = null, context = {}, ops = {}, signal }: SwiftCall,
): Promise<Reply> {
  signal?.throwIfAborted();
  const callId = `call-${++calls}`;
  open.set(callId, ops);

  return new Promise<Reply>((resolve, reject) => {
    const cancel = () => {
      native.cancelCall(callId);
      open.delete(callId);
      reject(signal?.reason ?? new Error("The agent was stopped"));
    };

    signal?.addEventListener("abort", cancel, { once: true });
    native
      .runHandler(callId, handler, JSON.stringify({ event, context }))
      .then((result) => resolve(JSON.parse(result) as Reply))
      .catch(reject)
      .finally(() => {
        open.delete(callId);
        signal?.removeEventListener("abort", cancel);
      });
  });
}
