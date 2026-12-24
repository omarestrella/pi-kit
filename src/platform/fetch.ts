import { host, type NativeResponse } from "./host";
import { ReadableStream, type ReadableStreamController } from "./streams";
import { TextDecoder } from "./text";
import { URL, URLSearchParams } from "./url";
import type { AbortSignal } from "./abort";

type HeadersInit = Headers | Iterable<readonly [string, string]> | Record<string, string>;

export class Headers {
  readonly #values = new Map<string, string>();

  constructor(init: HeadersInit = {}) {
    const pairs = Symbol.iterator in init ? init : Object.entries(init);

    for (const [name, value] of pairs as Iterable<[string, string]>) {
      this.append(name, value);
    }
  }

  append(name: string, value: string) {
    const old = this.get(name);
    this.set(name, old === null ? value : `${old}, ${String(value).trim()}`);
  }

  set(name: string, value: string) {
    this.#values.set(String(name).toLowerCase(), String(value).trim());
  }

  get(name: string) {
    return this.#values.get(String(name).toLowerCase()) ?? null;
  }

  has(name: string) {
    return this.#values.has(String(name).toLowerCase());
  }

  delete(name: string) {
    this.#values.delete(String(name).toLowerCase());
  }

  forEach(callback: (value: string, name: string, headers: Headers) => void) {
    for (const [name, value] of this) {
      callback(value, name, this);
    }
  }

  entries() {
    return [...this.#values].sort(([a], [b]) => (a < b ? -1 : 1))[Symbol.iterator]();
  }

  keys() {
    return [...this.entries()].map(([name]) => name)[Symbol.iterator]();
  }

  values() {
    return [...this.entries()].map(([, value]) => value)[Symbol.iterator]();
  }

  [Symbol.iterator]() {
    return this.entries();
  }
}

/** What `fetch` answers with. */
export class Response {
  readonly url: string;
  readonly status: number;
  readonly statusText: string;
  readonly ok: boolean;
  readonly headers: Headers;
  readonly body: ReadableStream<Uint8Array>;
  #used = false;

  constructor(body: ReadableStream<Uint8Array>, response: NativeResponse) {
    this.url = response.url;
    this.status = response.status;
    this.statusText = response.statusText;
    this.ok = response.status >= 200 && response.status < 300;
    this.headers = new Headers(response.headers);
    this.body = body;
  }

  get bodyUsed() {
    return this.#used;
  }

  async text() {
    if (this.#used || this.body.locked) {
      throw new TypeError("The response body was already read");
    }

    this.#used = true;
    const decoder = new TextDecoder();
    let text = "";

    for await (const chunk of this.body) {
      text += decoder.decode(chunk, { stream: true });
    }

    return text + decoder.decode();
  }

  async json() {
    return JSON.parse(await this.text());
  }
}

type FetchInit = {
  method?: string;
  headers?: HeadersInit;
  body?: string | URLSearchParams | null;
  redirect?: string;
  signal?: AbortSignal | null;
};

/** How much of a response waits in memory before Swift pauses the request. */
const bufferedBytes = 256 * 1024;

export async function fetch(input: string | URL | { url: string }, init: FetchInit = {}) {
  const { signal, body } = init;
  signal?.throwIfAborted();
  const headers = new Headers(init.headers);

  if (body instanceof URLSearchParams && !headers.has("content-type")) {
    headers.set("content-type", "application/x-www-form-urlencoded;charset=UTF-8");
  } else if (typeof body === "string" && !headers.has("content-type")) {
    headers.set("content-type", "text/plain;charset=UTF-8");
  } else if (body && typeof body !== "string" && !(body instanceof URLSearchParams)) {
    throw new TypeError("PiKit only sends text request bodies");
  }

  const request = {
    url: new URL(typeof input === "string" || input instanceof URL ? input : input.url).href,
    method: (init.method ?? "GET").toUpperCase(),
    headers: Object.fromEntries(headers),
    body: body ? String(body) : null,
    redirect: init.redirect ?? "follow",
  };

  return new Promise<Response>((resolve, reject) => {
    let controller!: ReadableStreamController<Uint8Array>;
    let paused = false;

    function abort() {
      host().cancelFetch(id);
      fail(signal!.reason);
    }

    const finish = () => signal?.removeEventListener("abort", abort);
    const fail = (reason: unknown) => {
      finish();
      // Whichever comes too late does nothing.
      reject(reason);
      controller.error(reason);
    };

    const stream = new ReadableStream<Uint8Array>(
      {
        start: (created) => {
          controller = created;
        },
        pull: () => {
          if (paused) {
            paused = false;
            host().resumeFetch(id);
          }
        },
        cancel: () => {
          finish();
          host().cancelFetch(id);
        },
      },
      { highWaterMark: bufferedBytes, size: (chunk) => chunk.byteLength },
    );

    const id = host().startFetch(
      request,
      (response) => resolve(new Response(stream, response)),
      (bytes) => {
        controller.enqueue(new Uint8Array(bytes));
        paused = controller.desiredSize <= 0;

        return !paused;
      },
      (failure) => {
        if (failure === null) {
          finish();
          controller.close();
        } else {
          fail(new TypeError(failure));
        }
      },
    );

    signal?.addEventListener("abort", abort);
  });
}
