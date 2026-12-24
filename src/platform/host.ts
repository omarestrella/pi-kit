/** What `ScriptHost.swift` installs as `globalThis.__piKitHost`: the parts of a web platform that need the system. */
export interface PlatformHost {
  setTimer(callback: () => void, milliseconds: number): number;
  clearTimer(id: number): void;
  /** Milliseconds on a clock that never goes back. */
  now(): number;
  randomBytes(count: number): number[];
  randomUUID(): string;
  /** Null when the URL is not valid. */
  parseURL(input: string, base: string | null): URLParts | null;
  /**
   * Starts a request and returns its id. `onChunk` returns false to pause it,
   * and `onEnd` gets a message when it failed. A cancelled request calls nothing.
   */
  startFetch(
    request: NativeRequest,
    onResponse: (response: NativeResponse) => void,
    onChunk: (bytes: ArrayBuffer) => boolean,
    onEnd: (failure: string | null) => void,
  ): number;
  resumeFetch(id: number): void;
  cancelFetch(id: number): void;
  log(level: string, message: string): void;
}

export type URLParts = {
  protocol: string;
  username: string;
  password: string;
  hostname: string;
  port: string;
  pathname: string;
  search: string;
  hash: string;
};

export type NativeRequest = {
  url: string;
  method: string;
  headers: Record<string, string>;
  body: string | null;
  redirect: string;
};

export type NativeResponse = {
  url: string;
  status: number;
  statusText: string;
  headers: Record<string, string>;
};

declare global {
  // eslint-disable-next-line no-var
  var __piKitHost: PlatformHost;
}

export const host = () => globalThis.__piKitHost;
