import { host, type URLParts } from "./host";

const decode = (text: string) => {
  const spaced = text.replaceAll("+", " ");

  try {
    return decodeURIComponent(spaced);
  } catch {
    return spaced;
  }
};

const encode = (text: string) =>
  encodeURIComponent(text.toWellFormed())
    .replace(/[!'()~]/g, (character) => `%${character.charCodeAt(0).toString(16).toUpperCase()}`)
    .replaceAll("%20", "+");

export class URLSearchParams {
  #pairs: [string, string][] = [];
  readonly #changed: ((query: string) => void) | undefined;

  constructor(
    init: string | Iterable<readonly [string, string]> | Record<string, string> = "",
    changed?: (query: string) => void,
  ) {
    if (typeof init === "string") {
      for (const part of init.replace(/^\?/, "").split("&").filter(Boolean)) {
        const [name, ...value] = part.split("=");
        this.#pairs.push([decode(name!), decode(value.join("="))]);
      }
    } else {
      const pairs = Symbol.iterator in init ? init : Object.entries(init);

      for (const [name, value] of pairs as Iterable<[string, string]>) {
        this.#pairs.push([String(name), String(value)]);
      }
    }

    this.#changed = changed;
  }

  get size() {
    return this.#pairs.length;
  }

  append(name: string, value: string) {
    this.#update([...this.#pairs, [String(name), String(value)]]);
  }

  set(name: string, value: string) {
    const first = this.#pairs.findIndex(([key]) => key === name);

    if (first < 0) {
      this.append(name, value);

      return;
    }

    this.#update(
      this.#pairs
        .filter(([key], index) => key !== name || index === first)
        .map(([key, old]) => [key, key === name ? String(value) : old]),
    );
  }

  delete(name: string) {
    this.#update(this.#pairs.filter(([key]) => key !== name));
  }

  get(name: string) {
    return this.#pairs.find(([key]) => key === name)?.[1] ?? null;
  }

  getAll(name: string) {
    return this.#pairs.filter(([key]) => key === name).map(([, value]) => value);
  }

  has(name: string) {
    return this.#pairs.some(([key]) => key === name);
  }

  forEach(callback: (value: string, name: string, params: URLSearchParams) => void) {
    for (const [name, value] of this.#pairs) {
      callback(value, name, this);
    }
  }

  *entries(): IterableIterator<[string, string]> {
    for (const [name, value] of this.#pairs) {
      yield [name, value];
    }
  }

  *keys() {
    for (const [name] of this.#pairs) {
      yield name;
    }
  }

  *values() {
    for (const [, value] of this.#pairs) {
      yield value;
    }
  }

  [Symbol.iterator]() {
    return this.entries();
  }

  toString() {
    return this.#pairs.map(([name, value]) => `${encode(name)}=${encode(value)}`).join("&");
  }

  #update(pairs: [string, string][]) {
    this.#pairs = pairs;
    this.#changed?.(this.toString());
  }
}

/** Swift parses the URL, so what is checked here is what the request goes to. */
export class URL {
  readonly #parts: URLParts;
  #searchParams: URLSearchParams;

  constructor(input: string | URL, base?: string | URL) {
    const parts = host().parseURL(String(input), base === undefined ? null : String(base));

    if (!parts) {
      throw new TypeError(`Invalid URL: ${String(input)}`);
    }

    // The bridge's own object is not one to keep and change.
    this.#parts = { ...parts };
    this.#searchParams = this.#params();
  }

  static canParse(input: string, base?: string) {
    return host().parseURL(String(input), base === undefined ? null : String(base)) !== null;
  }

  get protocol() {
    return this.#parts.protocol;
  }

  get username() {
    return this.#parts.username;
  }

  set username(value: string) {
    this.#parts.username = encodeURIComponent(value);
  }

  get password() {
    return this.#parts.password;
  }

  set password(value: string) {
    this.#parts.password = encodeURIComponent(value);
  }

  get hostname() {
    return this.#parts.hostname;
  }

  get port() {
    return this.#parts.port;
  }

  get host() {
    return this.port ? `${this.hostname}:${this.port}` : this.hostname;
  }

  get origin() {
    return ["http:", "https:"].includes(this.protocol) ? `${this.protocol}//${this.host}` : "null";
  }

  get pathname() {
    return this.#parts.pathname;
  }

  get search() {
    return this.#parts.search;
  }

  set search(value: string) {
    const query = String(value).replace(/^\?/, "");
    this.#parts.search = query ? `?${encodeURI(query).replaceAll("%25", "%")}` : "";
    this.#searchParams = this.#params();
  }

  get searchParams() {
    return this.#searchParams;
  }

  get hash() {
    return this.#parts.hash;
  }

  set hash(value: string) {
    const fragment = String(value).replace(/^#/, "");
    this.#parts.hash = fragment ? `#${encodeURI(fragment).replaceAll("%25", "%")}` : "";
  }

  get href() {
    const password = this.password ? `:${this.password}` : "";
    const user = this.username || password ? `${this.username}${password}@` : "";
    const authority = this.hostname || this.protocol === "file:" ? `//${user}${this.host}` : "";

    return `${this.protocol}${authority}${this.pathname}${this.search}${this.hash}`;
  }

  toString() {
    return this.href;
  }

  toJSON() {
    return this.href;
  }

  #params() {
    return new URLSearchParams(this.#parts.search, (query) => {
      this.#parts.search = query ? `?${query}` : "";
    });
  }
}
