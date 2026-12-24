import { DOMException } from "./abort";

const refuse = (value: unknown): never => {
  throw new DOMException(`${String(value)} could not be cloned.`, "DataCloneError");
};

const errors = { Error, EvalError, RangeError, ReferenceError, SyntaxError, TypeError, URIError };

/** Copies plain data. Anything with state of its own, such as a promise or a signal, is refused. */
export function structuredClone<T>(value: T): T {
  // Keeps shared references and cycles.
  const copies = new Map<object, unknown>();

  const clone = (source: unknown): unknown => {
    if (typeof source === "function" || typeof source === "symbol") {
      return refuse(source);
    }

    if (typeof source !== "object" || source === null) {
      return source;
    }

    if (copies.has(source)) {
      return copies.get(source);
    }

    const remember = <Copy>(copy: Copy) => {
      copies.set(source, copy);

      return copy;
    };

    if (source instanceof Date) {
      return remember(new Date(source.getTime()));
    }

    if (source instanceof RegExp) {
      return remember(new RegExp(source.source, source.flags));
    }

    if (source instanceof ArrayBuffer) {
      return remember(source.slice(0));
    }

    if (ArrayBuffer.isView(source)) {
      const view = source as Uint8Array;
      const View = view.constructor as Uint8ArrayConstructor;
      const buffer = clone(view.buffer) as ArrayBuffer;

      return remember(new View(buffer, view.byteOffset, view.length ?? view.byteLength));
    }

    if (source instanceof Map) {
      const copy = remember(new Map());

      for (const [key, entry] of source) {
        copy.set(clone(key), clone(entry));
      }

      return copy;
    }

    if (source instanceof Set) {
      const copy = remember(new Set());

      for (const entry of source) {
        copy.add(clone(entry));
      }

      return copy;
    }

    if (source instanceof Error) {
      const ErrorType = errors[source.name as keyof typeof errors] ?? Error;
      const copy = remember(new ErrorType(source.message));
      copy.stack = source.stack;

      if (Object.hasOwn(source, "cause")) {
        Object.defineProperty(copy, "cause", {
          value: clone(source.cause),
          configurable: true,
          writable: true,
        });
      }

      return copy;
    }

    const isArray = Array.isArray(source);

    // Instances of a class are copied as plain objects, but built-in types
    // with hidden state are not data.
    if (!isArray && Object.prototype.toString.call(source) !== "[object Object]") {
      return refuse(Object.prototype.toString.call(source));
    }

    const copy = remember((isArray ? new Array(source.length) : {}) as Record<string, unknown>);

    for (const [key, entry] of Object.entries(source)) {
      copy[key] = clone(entry);
    }

    return copy;
  };

  return clone(value) as T;
}
