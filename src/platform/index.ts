/**
 * The web platform Pi and its model clients expect, which a bare JavaScriptCore
 * context lacks. It has what they use and no more: `fetch` sends text, and
 * there are no uploads. Importing this installs it, so import it first.
 */
import { AbortController, AbortSignal, DOMException } from "./abort";
import { fetch, Headers, Response } from "./fetch";
import { host } from "./host";
import { ReadableStream } from "./streams";
import { structuredClone } from "./structured-clone";
import { atob, btoa, TextDecoder, TextEncoder } from "./text";
import { URL, URLSearchParams } from "./url";

function describe(value: unknown): string {
  if (typeof value === "string") {
    return value;
  }

  if (value instanceof Error) {
    const cause = value.cause === undefined ? "" : ` (caused by ${describe(value.cause)})`;

    return `${value.name}: ${value.message}${cause}`;
  }

  try {
    return JSON.stringify(value) ?? String(value);
  } catch {
    return String(value);
  }
}

const logger =
  (level: string) =>
  (...values: unknown[]) =>
    host().log(level, values.map(describe).join(" "));

// The model clients check for these with `instanceof`, but PiKit never makes one.
class Blob {}

class File extends Blob {}

class FormData {
  constructor() {
    throw new TypeError("PiKit does not support uploads");
  }
}

Object.assign(globalThis, {
  AbortController,
  AbortSignal,
  Blob,
  DOMException,
  File,
  FormData,
  Headers,
  ReadableStream,
  Response,
  TextDecoder,
  TextEncoder,
  URL,
  URLSearchParams,
  atob,
  btoa,
  fetch,
  structuredClone,
  console: {
    debug: logger("debug"),
    error: logger("error"),
    info: logger("info"),
    log: logger("log"),
    trace: logger("trace"),
    warn: logger("warn"),
  },
  crypto: {
    getRandomValues: (view: Uint8Array) => {
      new Uint8Array(view.buffer, view.byteOffset, view.byteLength).set(
        host().randomBytes(view.byteLength),
      );

      return view;
    },
    randomUUID: () => host().randomUUID(),
  },
  performance: { now: () => host().now() },
  queueMicrotask: (callback: () => void) => {
    // An error in the callback is reported, like any uncaught one.
    Promise.resolve()
      .then(callback)
      .catch((error) => console.error("Uncaught", error));
  },
  setTimeout: (callback: (...values: unknown[]) => void, delay?: number, ...values: unknown[]) =>
    host().setTimer(() => callback(...values), Math.max(0, Number(delay) || 0)),
  // Pi's storage lets other work run between two saves with this.
  setImmediate: (callback: (...values: unknown[]) => void, ...values: unknown[]) =>
    host().setTimer(() => callback(...values), 0),
  clearTimeout: (id?: number) => {
    if (typeof id === "number") {
      host().clearTimer(id);
    }
  },
});
