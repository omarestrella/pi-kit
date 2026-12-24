export class DOMException extends Error {
  readonly code = 0;

  constructor(message = "", name = "Error") {
    super(message);
    this.name = name;
  }
}

type AbortEvent = { type: "abort"; target: AbortSignal };
type Listener = ((event: AbortEvent) => void) | { handleEvent(event: AbortEvent): void };

/** The only event target Pi and its model clients use. */
export class AbortSignal {
  aborted = false;
  reason: unknown = undefined;
  onabort: ((event: AbortEvent) => void) | null = null;
  // A signal aborts once, so every listener runs at most once.
  readonly #listeners = new Set<Listener>();

  get [Symbol.toStringTag]() {
    return "AbortSignal";
  }

  static abort(reason?: unknown) {
    const signal = new AbortSignal();
    abortSignal(signal, reason);

    return signal;
  }

  static timeout(milliseconds: number) {
    const signal = new AbortSignal();
    setTimeout(
      () => abortSignal(signal, new DOMException("The operation timed out.", "TimeoutError")),
      milliseconds,
    );

    return signal;
  }

  static any(signals: Iterable<AbortSignal>) {
    const sources = [...signals];
    const signal = new AbortSignal();
    const aborted = sources.find((source) => source.aborted);

    if (aborted) {
      abortSignal(signal, aborted.reason);

      return signal;
    }

    const abort = (event: AbortEvent) => {
      for (const source of sources) {
        source.removeEventListener("abort", abort);
      }

      abortSignal(signal, event.target.reason);
    };

    for (const source of sources) {
      source.addEventListener("abort", abort);
    }

    return signal;
  }

  addEventListener(type: string, listener: Listener | null, options?: unknown) {
    const removal =
      typeof options === "object" && options !== null
        ? (options as { signal?: AbortSignal }).signal
        : undefined;

    if (type !== "abort" || !listener || removal?.aborted) {
      return;
    }

    this.#listeners.add(listener);
    removal?.addEventListener("abort", () => this.removeEventListener("abort", listener));
  }

  removeEventListener(type: string, listener: Listener | null) {
    if (type === "abort" && listener) {
      this.#listeners.delete(listener);
    }
  }

  throwIfAborted() {
    if (this.aborted) {
      throw this.reason;
    }
  }

  /** @internal */
  _abort(reason: unknown) {
    if (this.aborted) {
      return;
    }

    this.aborted = true;
    this.reason = reason;
    const event: AbortEvent = { type: "abort", target: this };
    const listeners = [...this.#listeners];

    for (const listener of this.onabort ? [this.onabort, ...listeners] : listeners) {
      if (listener !== this.onabort && !this.#listeners.delete(listener)) {
        // Removed by a listener before it.
        continue;
      }

      try {
        if (typeof listener === "function") {
          listener.call(this, event);
        } else {
          listener.handleEvent(event);
        }
      } catch (error) {
        console.error(error);
      }
    }
  }
}

function abortSignal(signal: AbortSignal, reason: unknown) {
  signal._abort(
    reason === undefined ? new DOMException("This operation was aborted", "AbortError") : reason,
  );
}

export class AbortController {
  readonly signal = new AbortSignal();

  abort(reason?: unknown) {
    abortSignal(this.signal, reason);
  }
}
