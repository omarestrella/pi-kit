/** A file system answer: the value, or why it failed. */
export type NativeResult<T> =
  | { ok: true; value: T }
  | { ok: false; code: NativeFileErrorCode; message: string };

export type NativeFileErrorCode =
  | "not_found"
  | "permission_denied"
  | "not_directory"
  | "is_directory"
  | "invalid"
  | "unknown";

export type NativeFileInfo = { kind: "file" | "directory"; size: number; mtimeMs: number };

/**
 * The folder the agent works in. Paths are relative to it ("" is the folder
 * itself) and never contain "." or ".." segments; the host refuses any path
 * that leaves the folder.
 */
export interface NativeFiles {
  info(path: string): NativeResult<NativeFileInfo>;
  list(path: string): NativeResult<({ name: string } & NativeFileInfo)[]>;
  readText(path: string): NativeResult<string>;
  readBase64(path: string): NativeResult<string>;
  /** Creates missing parent directories. */
  writeText(path: string, text: string): NativeResult<null>;
  writeBase64(path: string, base64: string): NativeResult<null>;
  createDir(path: string, recursive: boolean): NativeResult<null>;
  remove(path: string, recursive: boolean): NativeResult<null>;
  rename(from: string, to: string): NativeResult<null>;
}

/** A SQLite database. */
export interface NativeDatabase {
  /** Runs one statement and returns its rows. */
  rows(sql: string, params: unknown[]): NativeResult<object[]>;
  close(): void;
}

/** Installed by the Swift host as `globalThis.__piKitNative`. Ids are those Swift gave its objects. */
export interface PiKitNative {
  /** The folder of a `FolderEnvironment`. */
  files(environment: number): NativeFiles;
  /** Tells the app which files of the folder changed. */
  filesChanged(environment: number, paths: string[]): void;
  /** The database of a harness. */
  database(harness: number): NativeDatabase;
  /** A provider's saved credential as JSON, or null when none is saved. */
  credential(models: number, providerId: string): string | null;
  /** Saves (or, with null, deletes) a provider's credential, for example a refreshed sign-in. */
  saveCredential(models: number, providerId: string, credential: string | null): void;
  /** Refreshes a provider's sign-in, saves it, and resolves to the credential as JSON. */
  refreshCredential(models: number, providerId: string): Promise<string>;
  /** The models a provider the app describes has now, as `SwiftModel[]` in JSON. */
  providerModels(models: number, providerId: string): string;
  /**
   * Runs a Swift function: a tool, a hook, a task's step and so on. What it is
   * called with and what it resolves to are JSON, and it rejects when it throws.
   */
  runHandler(callId: string, handler: string, call: string): Promise<string>;
  /** Cancels the Swift task of a call. */
  cancelCall(callId: string): void;
}

declare global {
  // eslint-disable-next-line no-var
  var __piKitNative: PiKitNative;
}

export const native = () => {
  const bridge = globalThis.__piKitNative;

  if (!bridge) {
    throw new Error("PiKit's native bridge is not installed");
  }

  return bridge;
};
