type Source<T> = {
  start?(controller: ReadableStreamController<T>): unknown;
  /** Called whenever there is room for more. */
  pull?(controller: ReadableStreamController<T>): unknown;
  cancel?(reason?: unknown): unknown;
};

type Strategy<T> = { highWaterMark?: number; size?: (chunk: T) => number };

export interface ReadableStreamController<T> {
  readonly desiredSize: number;
  enqueue(chunk: T): void;
  close(): void;
  error(reason?: unknown): void;
}

type Read<T> = {
  resolve(result: ReadableStreamReadResult<T>): void;
  reject(reason: unknown): void;
};

/** The Streams Standard's `ReadableStream`, without byte readers, pipes and `tee`. */
export class ReadableStream<T = Uint8Array> {
  readonly #source: Source<T>;
  readonly #highWaterMark: number;
  readonly #size: (chunk: T) => number;
  readonly #controller: ReadableStreamController<T>;
  readonly #closed = Promise.withResolvers<undefined>();
  #queue: { chunk: T; size: number }[] = [];
  #queued = 0;
  #reads: Read<T>[] = [];
  /** `closing` still has chunks to read. */
  #state: "open" | "closing" | "closed" | "failed" = "open";
  #failure: unknown;
  #started = false;
  #pulling = false;
  #pullAgain = false;
  #reader: ReadableStreamReader<T> | undefined;

  constructor(source: Source<T> = {}, strategy: Strategy<T> = {}) {
    this.#source = source;
    this.#highWaterMark = strategy.highWaterMark ?? 1;
    this.#size = strategy.size ?? (() => 1);
    // Nobody has to watch `closed`.
    this.#closed.promise.catch(() => {});
    const desiredSize = () => this.#highWaterMark - this.#queued;
    this.#controller = {
      get desiredSize() {
        return desiredSize();
      },
      enqueue: (chunk) => this.#enqueue(chunk),
      close: () => this.#close(),
      error: (reason) => this.#fail(reason),
    };

    const started = source.start?.(this.#controller);
    Promise.resolve(started).then(
      () => {
        this.#started = true;
        this.#pull();
      },
      (error) => this.#fail(error),
    );
  }

  get locked() {
    return this.#reader !== undefined;
  }

  getReader(): ReadableStreamReader<T> {
    if (this.locked) {
      throw new TypeError("The stream already has a reader");
    }

    const reader = new ReadableStreamReader<T>({
      closed: this.#closed.promise,
      read: () => this.#read(),
      cancel: (reason) => this.#cancel(reason),
      release: () => {
        for (const read of this.#reads.splice(0)) {
          read.reject(new TypeError("The reader was released"));
        }

        this.#reader = undefined;
      },
    });

    this.#reader = reader;

    return reader;
  }

  async cancel(reason?: unknown) {
    if (this.locked) {
      throw new TypeError("The stream has a reader");
    }

    await this.#cancel(reason);
  }

  async *[Symbol.asyncIterator]() {
    const reader = this.getReader();
    let finished = false;

    try {
      while (true) {
        const { done, value } = await reader.read();

        if (done) {
          finished = true;

          return;
        }

        yield value;
      }
    } finally {
      if (!finished) {
        await reader.cancel();
      }

      reader.releaseLock();
    }
  }

  #read() {
    return new Promise<ReadableStreamReadResult<T>>((resolve, reject) => {
      const next = this.#queue.shift();

      if (next) {
        this.#queued -= next.size;
        resolve({ done: false, value: next.chunk });

        if (this.#state === "closing" && this.#queue.length === 0) {
          this.#finish();
        }
      } else if (this.#state === "failed") {
        reject(this.#failure);
      } else if (this.#state === "closed") {
        resolve({ done: true, value: undefined });
      } else {
        this.#reads.push({ resolve, reject });
      }

      this.#pull();
    });
  }

  #enqueue(chunk: T) {
    if (this.#state !== "open") {
      throw new TypeError("The stream is closed");
    }

    const read = this.#reads.shift();

    if (read) {
      read.resolve({ done: false, value: chunk });
    } else {
      const size = this.#size(chunk);
      this.#queue.push({ chunk, size });
      this.#queued += size;
    }

    this.#pull();
  }

  #close() {
    if (this.#state !== "open") {
      throw new TypeError("The stream is closed");
    }

    if (this.#queue.length > 0) {
      this.#state = "closing";
    } else {
      this.#finish();
    }
  }

  #finish() {
    this.#state = "closed";

    for (const read of this.#reads.splice(0)) {
      read.resolve({ done: true, value: undefined });
    }

    this.#closed.resolve(undefined);
  }

  #fail(reason: unknown) {
    if (this.#state === "closed" || this.#state === "failed") {
      return;
    }

    this.#state = "failed";
    this.#failure = reason;
    this.#clear();

    for (const read of this.#reads.splice(0)) {
      read.reject(reason);
    }

    this.#closed.reject(reason);
  }

  async #cancel(reason: unknown) {
    if (this.#state === "failed") {
      throw this.#failure;
    }

    if (this.#state === "closed") {
      return;
    }

    this.#clear();
    this.#finish();
    await this.#source.cancel?.(reason);
  }

  #clear() {
    this.#queue = [];
    this.#queued = 0;
  }

  #pull() {
    const wanted = this.#reads.length > 0 || this.#controller.desiredSize > 0;

    if (!this.#source.pull || !this.#started || !wanted || this.#state !== "open") {
      return;
    }

    if (this.#pulling) {
      this.#pullAgain = true;

      return;
    }

    this.#pulling = true;
    new Promise((resolve) => resolve(this.#source.pull!(this.#controller))).then(
      () => {
        this.#pulling = false;

        if (this.#pullAgain) {
          this.#pullAgain = false;
          this.#pull();
        }
      },
      (error) => this.#fail(error),
    );
  }
}

type ReaderAccess<T> = {
  closed: Promise<undefined>;
  read(): Promise<ReadableStreamReadResult<T>>;
  cancel(reason?: unknown): Promise<void>;
  release(): void;
};

export class ReadableStreamReader<T> {
  readonly closed: Promise<undefined>;
  #access: ReaderAccess<T> | undefined;

  constructor(access: ReaderAccess<T>) {
    this.closed = access.closed;
    this.#access = access;
  }

  async read() {
    return this.#active().read();
  }

  async cancel(reason?: unknown) {
    await this.#active().cancel(reason);
  }

  releaseLock() {
    this.#access?.release();
    this.#access = undefined;
  }

  #active() {
    if (!this.#access) {
      throw new TypeError("The reader was released");
    }

    return this.#access;
  }
}
