import { afterEach, describe, expect, it, vi } from "vitest";
import * as abort from "../../src/platform/abort";
import { fetch, Headers } from "../../src/platform/fetch";
import type { NativeRequest, PlatformHost } from "../../src/platform/host";
import * as streams from "../../src/platform/streams";
import { structuredClone } from "../../src/platform/structured-clone";
import * as text from "../../src/platform/text";
import { URLSearchParams } from "../../src/platform/url";

// Node has the real thing, so most of these compare PiKit's answers with Node's.
const nodes = globalThis;

const outcome = (work: () => unknown) => {
  try {
    return { value: work() };
  } catch (error) {
    return { error: (error as Error).name };
  }
};

describe("text", () => {
  const strings = [
    "",
    "plain",
    "é ü ß",
    "日本語",
    "🥖 bread",
    "\ud800 alone \udc00",
    "a\0b",
    "\ufeffx",
  ];

  it.each(strings)("encodes %j like Node", (value) => {
    expect(new text.TextEncoder().encode(value)).toEqual(new nodes.TextEncoder().encode(value));
  });

  it("decodes valid, broken and split bytes like Node", () => {
    const samples = [
      ...strings.map((value) => [...new nodes.TextEncoder().encode(value)]),
      [0xc0, 0x80],
      [0xe0, 0x80, 0x80],
      [0xed, 0xa0, 0x80],
      [0xf0, 0x9f, 0x41],
      [0xf4, 0x90, 0x80, 0x80],
      [0xe2, 0x82],
      [0x80, 0x41, 0xff],
      [0xef, 0xbb, 0xbf, 0xef, 0xbb, 0xbf, 0x41],
    ];

    // Deterministic noise finds what the list above forgets.
    let seed = 7;

    for (let sample = 0; sample < 500; sample++) {
      samples.push(
        Array.from({ length: 12 }, () => {
          seed = (seed * 1103515245 + 12345) % 2 ** 31;

          return [0x41, 0x80, 0xbf, 0xc3, 0xe2, 0xed, 0xf0, 0xf4, 0x9f, 0xa0][(seed >> 8) % 10]!;
        }),
      );
    }

    for (const sample of samples) {
      const bytes = Uint8Array.from(sample);
      expect(new text.TextDecoder().decode(bytes)).toBe(new nodes.TextDecoder().decode(bytes));

      const ours = new text.TextDecoder();
      const theirs = new nodes.TextDecoder();

      for (const byte of sample) {
        const options = { stream: true };
        expect(ours.decode(Uint8Array.of(byte), options)).toBe(
          theirs.decode(Uint8Array.of(byte), options),
        );
      }

      expect(ours.decode()).toBe(theirs.decode());
    }
  });

  it("decodes long text", () => {
    const long = "日本 bread 🥖 ".repeat(20_000);
    expect(new text.TextDecoder().decode(new nodes.TextEncoder().encode(long))).toBe(long);
  });

  it("refuses broken bytes when fatal, and other encodings", () => {
    const decoder = new text.TextDecoder("utf-8", { fatal: true });
    expect(() => decoder.decode(Uint8Array.of(0xff))).toThrow(TypeError);
    expect(() => new text.TextDecoder("utf-16")).toThrow(RangeError);
  });

  it.each(["", "YQ==", "YQ", "Y Q = =", "YWI=", "/+8=", "Y", "YQ=", "Y*==", "YQ==="])(
    "atob(%j) is Node's",
    (value) => {
      expect(outcome(() => text.atob(value))).toEqual(outcome(() => nodes.atob(value)));
    },
  );

  it.each(["", "a", "ab", "abc", "\xff\0", "é", "日"])("btoa(%j) is Node's", (value) => {
    expect(outcome(() => text.btoa(value))).toEqual(outcome(() => nodes.btoa(value)));
  });
});

describe("structuredClone", () => {
  it("copies data like Node", () => {
    const shared = { a: 1 };
    const bytes = Uint8Array.of(1, 2, 3, 4);
    const value = {
      shared,
      again: shared,
      list: [1, undefined, null, "x", 2n],
      date: new Date(5),
      pattern: /a+/gi,
      map: new Map([[shared, new Set([1])]]),
      part: bytes.subarray(1, 3),
      view: new DataView(bytes.buffer, 1, 2),
      error: new RangeError("far", { cause: "why" }),
      instance: new (class Point {
        x = 1;
      })(),
    };

    const copy = structuredClone(value);
    expect(copy).toEqual(nodes.structuredClone(value));
    expect(copy.again).toBe(copy.shared);
    expect(copy.shared).not.toBe(shared);
    expect([...copy.map.keys()][0]).toBe(copy.shared);
    expect(copy.error).toBeInstanceOf(RangeError);
  });

  it("keeps cycles", () => {
    const value: { self?: unknown } = {};
    value.self = value;
    const copy = structuredClone(value);
    expect(copy.self).toBe(copy);
  });

  it.each([() => {}, Symbol("s"), Promise.resolve(), new WeakMap(), new abort.AbortSignal()])(
    "refuses %o",
    (value) => {
      expect(() => structuredClone({ value })).toThrow(
        expect.objectContaining({ name: "DataCloneError" }),
      );
    },
  );
});

describe("URLSearchParams", () => {
  it.each(["", "?a=1&b=2&a=3", "q=a+b%20c&e=%C3%A9", "a&b=&=c&&d==e", "x=%E0%A4"])(
    "reads %j like Node",
    (query) => {
      // Node also decodes what it can of a broken sequence.
      const ours = [...new URLSearchParams(query)];
      expect(ours).toEqual(
        query === "x=%E0%A4" ? [["x", "%E0%A4"]] : [...new nodes.URLSearchParams(query)],
      );
    },
  );

  it("writes and changes like Node", () => {
    const results = [URLSearchParams, nodes.URLSearchParams].map((Params) => {
      const params = new Params({ q: "bread & 'butter' (é) ~*-._", page: "1" });
      params.append("q", "more");
      params.set("q", "one\ud800");
      params.append("z", "+");
      params.delete("page");

      return [params.toString(), params.getAll("z"), params.has("page")];
    });

    expect(results[0]).toEqual(results[1]);
  });
});

describe("Headers", () => {
  it("reads and joins like Node", () => {
    const results = [Headers, nodes.Headers].map((Type) => {
      const headers = new Type([
        ["X-B", " 2 "],
        ["accept", "a"],
      ]);

      headers.append("Accept", "b");
      headers.set("x-c", "3");
      headers.delete("X-C");

      return [
        [...headers],
        headers.get("ACCEPT"),
        headers.get("none"),
        [...new Type([...headers]).keys()],
      ];
    });

    expect(results[0]).toEqual(results[1]);
  });
});

describe("AbortSignal", () => {
  it("aborts once, in order, and survives a listener that throws", () => {
    const error = vi.spyOn(console, "error").mockImplementation(() => {});
    const controller = new abort.AbortController();
    const calls: string[] = [];
    const removed = () => calls.push("removed");
    controller.signal.onabort = () => calls.push("onabort");
    controller.signal.addEventListener("abort", () => {
      calls.push("first");
      controller.signal.removeEventListener("abort", removed);

      throw new Error("listener");
    });

    controller.signal.addEventListener("abort", removed);
    controller.signal.addEventListener("abort", { handleEvent: () => calls.push("object") });
    controller.abort();
    controller.abort("again");

    expect(calls).toEqual(["onabort", "first", "object"]);
    expect(error).toHaveBeenCalledOnce();
    expect(controller.signal.reason).toMatchObject({ name: "AbortError" });
    expect(() => controller.signal.throwIfAborted()).toThrow("aborted");
    error.mockRestore();
  });

  it("follows any of several signals", () => {
    const [first, second] = [new abort.AbortController(), new abort.AbortController()];
    const any = abort.AbortSignal.any([first.signal, second.signal]);
    second.abort("second");
    first.abort("first");
    expect(any.reason).toBe("second");
    expect(abort.AbortSignal.any([first.signal]).reason).toBe("first");
  });

  it("times out", async () => {
    const signal = abort.AbortSignal.timeout(1);
    await new Promise((resolve) => signal.addEventListener("abort", resolve));
    expect(signal.reason).toMatchObject({ name: "TimeoutError" });
  });
});

describe.each([
  ["PiKit's", streams.ReadableStream],
  ["Node's", nodes.ReadableStream as unknown as typeof streams.ReadableStream],
])("%s ReadableStream", (_name, ReadableStream) => {
  it("pulls while there is room, then as it is read", async () => {
    let made = 0;
    const stream = new ReadableStream<number>(
      {
        pull(controller) {
          controller.enqueue(++made);

          if (made === 5) {
            controller.close();
          }
        },
      },
      { highWaterMark: 2 },
    );

    await new Promise((resolve) => setTimeout(resolve));
    expect(made).toBe(2);
    const read: number[] = [];

    for await (const value of stream) {
      read.push(value);
    }

    expect(read).toEqual([1, 2, 3, 4, 5]);
    expect(stream.locked).toBe(false);
  });

  it("fails reads after an error", async () => {
    const stream = new ReadableStream<number>({
      start(controller) {
        controller.enqueue(1);
        controller.error(new Error("broken"));
      },
    });

    const reader = stream.getReader();
    await expect(reader.read()).rejects.toThrow("broken");
    await expect(reader.closed).rejects.toThrow("broken");
    expect(() => stream.getReader()).toThrow(TypeError);
  });

  it("tells the source when it is cancelled, once", async () => {
    const cancel = vi.fn();
    const stream = new ReadableStream<number>({ cancel });
    const reader = stream.getReader();
    const waiting = reader.read();
    await reader.cancel("enough");
    await reader.cancel("again");
    expect(await waiting).toEqual({ done: true, value: undefined });
    expect(cancel.mock.calls).toEqual([["enough"]]);
  });

  it("cancels when a loop stops early", async () => {
    const cancel = vi.fn();
    const stream = new ReadableStream<number>({
      start: (controller) => controller.enqueue(1),
      cancel,
    });

    for await (const _ of stream) {
      break;
    }

    expect(cancel).toHaveBeenCalledOnce();
  });
});

describe("fetch", () => {
  afterEach(() => {
    delete (globalThis as { __piKitHost?: unknown }).__piKitHost;
  });

  function install() {
    const started: { request: NativeRequest; callbacks: Parameters<PlatformHost["startFetch"]> }[] =
      [];

    const host = {
      parseURL: (input: string) => {
        const url = new nodes.URL(input);
        const { protocol, username, password, hostname, port, pathname, search, hash } = url;

        return { protocol, username, password, hostname, port, pathname, search, hash };
      },
      startFetch: vi.fn((...callbacks: Parameters<PlatformHost["startFetch"]>) => {
        started.push({ request: callbacks[0], callbacks });

        return started.length;
      }),
      resumeFetch: vi.fn(),
      cancelFetch: vi.fn(),
    };

    globalThis.__piKitHost = host as unknown as PlatformHost;

    return { host, started };
  }

  const answer = { url: "https://example.com/", status: 200, statusText: "ok", headers: {} };

  it("sends text and reads the streamed answer", async () => {
    const { started } = install();
    const pending = fetch("https://example.com/", {
      method: "post",
      headers: { "Content-Type": "application/json" },
      body: "{}",
    });

    const { request, callbacks } = started[0]!;
    expect(request).toEqual({
      url: "https://example.com/",
      method: "POST",
      headers: { "content-type": "application/json" },
      body: "{}",
      redirect: "follow",
    });

    callbacks[1](answer);
    const response = await pending;
    const bytes = new nodes.TextEncoder().encode('{"a":"é"}');
    callbacks[2](bytes.slice(0, 7).buffer);
    callbacks[2](bytes.slice(7).buffer);
    callbacks[3](null);
    expect(await response.json()).toEqual({ a: "é" });
    await expect(response.text()).rejects.toThrow("already read");
  });

  it("pauses a response nobody reads, and resumes it", async () => {
    const { host, started } = install();
    const pending = fetch("https://example.com/");
    const [, onResponse, onChunk] = started[0]!.callbacks;
    onResponse(answer);
    const reader = (await pending).body.getReader();
    expect(onChunk(new ArrayBuffer(1000))).toBe(true);
    expect(onChunk(new ArrayBuffer(300_000))).toBe(false);
    await reader.read();
    expect(host.resumeFetch).not.toHaveBeenCalled();
    await reader.read();
    await Promise.resolve();
    expect(host.resumeFetch).toHaveBeenCalledExactlyOnceWith(1);
  });

  it("aborts before, during and after the answer", async () => {
    const { host, started } = install();
    await expect(
      fetch("https://example.com/", { signal: abort.AbortSignal.abort("early") }),
    ).rejects.toBe("early");

    expect(started).toHaveLength(0);

    const first = new abort.AbortController();
    const waiting = fetch("https://example.com/", { signal: first.signal });
    first.abort("waiting");
    await expect(waiting).rejects.toBe("waiting");
    expect(host.cancelFetch).toHaveBeenLastCalledWith(1);

    const second = new abort.AbortController();
    const streaming = fetch("https://example.com/", { signal: second.signal });
    started[1]!.callbacks[1](answer);
    const reading = (await streaming).text();
    second.abort("streaming");
    await expect(reading).rejects.toBe("streaming");
    expect(host.cancelFetch).toHaveBeenLastCalledWith(2);
  });

  it("reports failures, including one before it returns", async () => {
    const { host, started } = install();
    const pending = fetch("https://example.com/");
    started[0]!.callbacks[3]("The network connection was lost.");
    await expect(pending).rejects.toThrow("The network connection was lost.");

    host.startFetch.mockImplementation((...callbacks) => {
      callbacks[3]("refused");

      return 9;
    });

    await expect(fetch("https://example.com/")).rejects.toThrow("refused");
  });
});
