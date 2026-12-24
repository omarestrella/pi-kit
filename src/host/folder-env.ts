import type { Context } from "@earendil-works/chord/context";
import {
  ExecutionError,
  FileError,
  LineScanner,
  err,
  ok,
  type BinaryReader,
  type DirReader,
  type ExecutionEnv,
  type FileErrorCode,
  type FileInfo,
  type FileListing,
  type FileWatcher,
  type LineScan,
  type ListFilesOptions,
  type Result,
  type ShellExecResult,
  type TextLine,
  type TextLineReader,
} from "@earendil-works/pi-durable/env";
import type { NativeFileInfo, NativeFiles, NativeResult } from "./native";
import { decodeBase64, encodeBase64 } from "./base64";

/** The folder as the agent sees it. Paths in prompts and tools are relative to it. */
export const WORKSPACE_ROOT = "/workspace";

/** Files the app adds beside the folder's own, such as skills. They are not on disk. */
export type ReadOnlyFolder = {
  /** Where the agent finds them, relative to the folder. */
  path: string;
  /** Contents by path inside it. */
  files: Readonly<Record<string, string>>;
};

/** The aborted result every operation returns once its context is cancelled. */
function aborted(
  context: Context | undefined,
  path?: string,
): Result<never, FileError> | undefined {
  return context?.abortSignal?.aborted
    ? err(new FileError("aborted", "The operation was aborted", path))
    : undefined;
}

type Resolved =
  | { kind: "folder"; relative: string }
  | { kind: "readOnly"; relative: string }
  | { kind: "outside" };

function normalize(path: string): string | undefined {
  const parts: string[] = [];

  for (const part of path.split("/")) {
    if (part === "" || part === ".") {
      continue;
    }

    if (part === "..") {
      if (!parts.length) {
        return undefined;
      }

      parts.pop();
      continue;
    }

    parts.push(part);
  }

  return `/${parts.join("/")}`;
}

export type FolderExecutionEnvOptions = {
  readOnlyFolder?: ReadOnlyFolder;
  /** File and folder names the app keeps for itself; the agent never sees them. */
  hiddenNames?: readonly string[];
  /** Called with the relative paths each successful change touched. */
  onChange?(paths: string[]): void;
};

/**
 * pi-durable's execution environment over one folder on the device. Files are
 * read and written whole through the native bridge, so ranged reads slice an
 * in-memory copy. There is no shell.
 */
export class FolderExecutionEnv implements ExecutionEnv {
  readonly id = "folder";
  cwd = WORKSPACE_ROOT;
  private readonly readOnlyRoot: string | undefined;
  private readonly readOnlyFiles: Readonly<Record<string, string>>;
  private readonly hiddenNames: ReadonlySet<string>;
  private readonly onChange: (paths: string[]) => void;

  constructor(
    private readonly files: NativeFiles,
    options: FolderExecutionEnvOptions = {},
  ) {
    this.readOnlyRoot =
      options.readOnlyFolder && `${WORKSPACE_ROOT}/${options.readOnlyFolder.path}`;

    this.readOnlyFiles = options.readOnlyFolder?.files ?? {};
    this.hiddenNames = new Set(options.hiddenNames);
    this.onChange = options.onChange ?? (() => {});
  }

  // MARK: Paths

  private absolute(path: string) {
    return normalize(path.startsWith("/") ? path : `${this.cwd}/${path}`);
  }

  private resolve(path: string): Resolved {
    const absolute = this.absolute(path);

    const readOnlyRoot = this.readOnlyRoot;

    if (
      readOnlyRoot !== undefined &&
      (absolute === readOnlyRoot || absolute?.startsWith(`${readOnlyRoot}/`))
    ) {
      return { kind: "readOnly", relative: absolute.slice(readOnlyRoot.length + 1) };
    }

    if (absolute === WORKSPACE_ROOT || absolute?.startsWith(`${WORKSPACE_ROOT}/`)) {
      const relative = absolute.slice(WORKSPACE_ROOT.length + 1);

      if (relative.split("/").some((segment) => this.hiddenNames.has(segment))) {
        return { kind: "outside" };
      }

      return { kind: "folder", relative };
    }

    return { kind: "outside" };
  }

  private refuse(path: string, write = false): FileError {
    const resolved = this.resolve(path);

    return resolved.kind === "readOnly" && write
      ? new FileError("permission_denied", `${path} is read-only`, path)
      : new FileError("permission_denied", `${path} is outside the workspace`, path);
  }

  private fail<T>(path: string, result: NativeResult<unknown>): Result<T, FileError> {
    if (result.ok) {
      throw new Error("A successful native result is not a failure");
    }

    return err(new FileError(result.code as FileErrorCode, result.message, path));
  }

  async absolutePath(path: string): Promise<Result<string, FileError>> {
    const absolute = this.absolute(path);

    return absolute === undefined
      ? err(new FileError("invalid", `${path} is above the file system root`, path))
      : ok(absolute);
  }

  async joinPath(parts: string[]): Promise<Result<string, FileError>> {
    const joined = normalize(parts.join("/"));

    return joined === undefined
      ? err(new FileError("invalid", "The path is above the file system root"))
      : ok(parts[0]?.startsWith("/") ? joined : joined.slice(1));
  }

  async canonicalPath(path: string): Promise<Result<string, FileError>> {
    return this.absolutePath(path);
  }

  // MARK: Read-only files

  private readOnlyPaths(relative: string) {
    const prefix = relative ? `${relative}/` : "";

    return Object.keys(this.readOnlyFiles).filter((path) => path.startsWith(prefix));
  }

  private readOnlyInfo(relative: string, absolute: string): FileInfo | undefined {
    const name = absolute.split("/").at(-1) ?? "";
    const text = this.readOnlyFiles[relative];

    if (text !== undefined) {
      return { name, path: absolute, kind: "file", size: encodeUTF8(text).length, mtimeMs: 0 };
    }

    return this.readOnlyPaths(relative).length || relative === ""
      ? { name, path: absolute, kind: "directory", size: 0, mtimeMs: 0 }
      : undefined;
  }

  // MARK: Reading

  async fileInfo(path: string, context?: Context): Promise<Result<FileInfo, FileError>> {
    const stop = aborted(context, path);

    if (stop) {
      return stop;
    }

    const absolute = this.absolute(path) ?? path;
    const resolved = this.resolve(path);

    if (resolved.kind === "readOnly") {
      const info = this.readOnlyInfo(resolved.relative, absolute);

      return info ? ok(info) : err(new FileError("not_found", `${path} does not exist`, path));
    }

    if (resolved.kind === "outside") {
      return err(this.refuse(path));
    }

    const result = this.files.info(resolved.relative);

    return result.ok ? ok(fileInfo(absolute, result.value)) : this.fail(path, result);
  }

  async exists(path: string): Promise<Result<boolean, FileError>> {
    const info = await this.fileInfo(path);

    if (info.ok) {
      return ok(true);
    }

    return info.error.code === "not_found" || info.error.code === "permission_denied"
      ? ok(false)
      : err(info.error);
  }

  async readTextFile(path: string, context?: Context): Promise<Result<string, FileError>> {
    const stop = aborted(context, path);

    if (stop) {
      return stop;
    }

    const resolved = this.resolve(path);

    if (resolved.kind === "readOnly") {
      const text = this.readOnlyFiles[resolved.relative];

      return text === undefined
        ? err(new FileError("not_found", `${path} does not exist`, path))
        : ok(text);
    }

    if (resolved.kind === "outside") {
      return err(this.refuse(path));
    }

    const result = this.files.readText(resolved.relative);

    return result.ok ? ok(result.value) : this.fail(path, result);
  }

  async readBinaryFile(path: string, context?: Context): Promise<Result<Uint8Array, FileError>> {
    const stop = aborted(context, path);

    if (stop) {
      return stop;
    }

    const resolved = this.resolve(path);

    if (resolved.kind === "readOnly") {
      const text = this.readOnlyFiles[resolved.relative];

      return text === undefined
        ? err(new FileError("not_found", `${path} does not exist`, path))
        : ok(encodeUTF8(text));
    }

    if (resolved.kind === "outside") {
      return err(this.refuse(path));
    }

    const result = this.files.readBase64(resolved.relative);

    return result.ok ? ok(decodeBase64(result.value)) : this.fail(path, result);
  }

  async openTextLineReader(
    path: string,
    context?: Context,
  ): Promise<Result<TextLineReader, FileError>> {
    const text = await this.readTextFile(path, context);

    return text.ok ? ok(new MemoryTextLineReader(text.value)) : text;
  }

  async readTextLines(
    path: string,
    options: { maxLines?: number } | undefined,
  ): Promise<Result<string[], FileError>> {
    if (options?.maxLines !== undefined && options.maxLines <= 0) {
      return ok([]);
    }

    const text = await this.readTextFile(path);

    if (!text.ok) {
      return text;
    }

    const lines = text.value.split("\n");

    if (lines.at(-1) === "") {
      lines.pop();
    }

    return ok(options?.maxLines === undefined ? lines : lines.slice(0, options.maxLines));
  }

  async openBinaryReader(
    path: string,
    _options?: unknown,
    context?: Context,
  ): Promise<Result<BinaryReader, FileError>> {
    const info = await this.fileInfo(path, context);

    if (!info.ok) {
      return info;
    }

    if (info.value.kind === "directory") {
      return err(new FileError("is_directory", `${path} is a directory`, path));
    }

    const bytes = await this.readBinaryFile(path);

    return bytes.ok ? ok(new MemoryBinaryReader(info.value, bytes.value)) : bytes;
  }

  async listDir(path: string, context?: Context): Promise<Result<FileInfo[], FileError>> {
    const stop = aborted(context, path);

    if (stop) {
      return stop;
    }

    const absolute = this.absolute(path) ?? path;
    const resolved = this.resolve(path);

    if (resolved.kind === "readOnly") {
      const names = new Set(
        this.readOnlyPaths(resolved.relative).map(
          (file) => file.slice(resolved.relative ? resolved.relative.length + 1 : 0).split("/")[0]!,
        ),
      );

      const entries = [...names].sort().map((name) => {
        const relative = resolved.relative ? `${resolved.relative}/${name}` : name;

        return this.readOnlyInfo(relative, `${absolute}/${name}`)!;
      });

      return entries.length || resolved.relative === ""
        ? ok(entries)
        : err(new FileError("not_found", `${path} does not exist`, path));
    }

    if (resolved.kind === "outside") {
      return err(this.refuse(path));
    }

    const result = this.files.list(resolved.relative);

    if (!result.ok) {
      return this.fail(path, result);
    }

    const entries = result.value
      .filter((entry) => !this.hiddenNames.has(entry.name))
      .map((entry) => fileInfo(`${absolute === "/" ? "" : absolute}/${entry.name}`, entry));

    return ok(entries.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0)));
  }

  async openDirReader(path: string, context?: Context): Promise<Result<DirReader, FileError>> {
    const entries = await this.listDir(path, context);

    // Entries removed after opening are skipped when their page is read.
    return entries.ok
      ? ok(new MemoryDirReader(entries.value, (entry) => this.fileInfo(entry.path)))
      : entries;
  }

  /** Depth first in code-unit name order, like pi-durable's Node environment. */
  async listFiles(
    path: string,
    options: ListFilesOptions | undefined,
    context?: Context,
  ): Promise<Result<FileListing, FileError>> {
    const maxEntries = options?.maxEntries ?? 50_000;
    const maxBytes = options?.maxBytes ?? 4 * 1024 * 1024;
    const timeoutMs = options?.timeoutMs ?? 10_000;

    if (
      [maxEntries, maxBytes, timeoutMs].some((value) => !Number.isSafeInteger(value) || value < 0)
    ) {
      return err(new FileError("invalid", "Invalid listing bounds", path));
    }

    const stop = aborted(context, path);

    if (stop) {
      return stop;
    }

    const root = await this.fileInfo(path, context);

    if (!root.ok) {
      return root;
    }

    if (root.value.kind !== "directory") {
      return err(new FileError("not_directory", `${path} is not a directory`, path));
    }

    const exclude = new Set(options?.exclude ?? []);
    const deadline = Date.now() + timeoutMs;
    const listing: FileListing = { entries: [], truncated: false };
    let bytes = 0;

    const visit = async (directory: string, prefix: string): Promise<FileError | "stop" | void> => {
      const entries = await this.listDir(directory, context);

      if (!entries.ok) {
        return entries.error.code === "aborted" ? entries.error : undefined;
      }

      for (const entry of entries.value) {
        if (exclude.has(entry.name) || (options?.hidden === false && entry.name.startsWith("."))) {
          continue;
        }

        const relative = `${prefix}${entry.name}`;
        const size = encodeUTF8(relative).length + 2;

        if (
          listing.entries.length >= maxEntries ||
          bytes + size > maxBytes ||
          Date.now() > deadline
        ) {
          listing.truncated = true;

          return "stop";
        }

        listing.entries.push({ path: relative, kind: entry.kind });
        bytes += size;

        if (entry.kind === "directory") {
          const result = await visit(entry.path, `${relative}/`);

          if (result) {
            return result;
          }
        }
      }
    };

    const result = await visit(root.value.path, "");

    return result instanceof FileError ? err(result) : ok(listing);
  }

  // MARK: Writing

  private writable(path: string): Resolved | FileError {
    const resolved = this.resolve(path);

    return resolved.kind === "folder" && resolved.relative !== ""
      ? resolved
      : this.refuse(path, true);
  }

  async writeFile(
    path: string,
    content: string | Uint8Array,
    context?: Context,
  ): Promise<Result<void, FileError>> {
    const stop = aborted(context, path);

    if (stop) {
      return stop;
    }

    const target = this.writable(path);

    if (target instanceof FileError) {
      return err(target);
    }

    const relative = (target as { relative: string }).relative;
    const result =
      typeof content === "string"
        ? this.files.writeText(relative, content)
        : this.files.writeBase64(relative, encodeBase64(content));

    if (!result.ok) {
      return this.fail(path, result);
    }

    this.onChange([relative]);

    return ok(undefined);
  }

  async appendFile(
    path: string,
    content: string | Uint8Array,
    context?: Context,
  ): Promise<Result<void, FileError>> {
    const existing = await this.readBinaryFile(path, context);

    if (!existing.ok && existing.error.code !== "not_found") {
      return existing;
    }

    const before = existing.ok ? existing.value : new Uint8Array();
    const added = typeof content === "string" ? encodeUTF8(content) : content;
    const combined = new Uint8Array(before.length + added.length);
    combined.set(before);
    combined.set(added, before.length);

    return this.writeFile(path, combined);
  }

  async truncateFile(
    path: string,
    size: number,
    context?: Context,
  ): Promise<Result<void, FileError>> {
    const existing = await this.readBinaryFile(path, context);

    if (!existing.ok) {
      return existing;
    }

    const truncated = new Uint8Array(size);
    truncated.set(existing.value.subarray(0, size));

    return this.writeFile(path, truncated);
  }

  // Only pi-durable's JSONL storage flushes, and conversations are in SQLite.
  async flushFile(): Promise<Result<void, FileError>> {
    return ok(undefined);
  }

  async flushDir(path: string, context?: Context): Promise<Result<void, FileError>> {
    const info = await this.fileInfo(path, context);

    if (!info.ok) {
      return info;
    }

    return info.value.kind === "directory"
      ? ok(undefined)
      : err(new FileError("not_directory", `${path} is not a directory`, path));
  }

  async renameFile(
    sourcePath: string,
    destinationPath: string,
    context?: Context,
  ): Promise<Result<void, FileError>> {
    const stop = aborted(context, sourcePath);

    if (stop) {
      return stop;
    }

    const source = this.writable(sourcePath);
    const destination = this.writable(destinationPath);

    if (source instanceof FileError) {
      return err(source);
    }

    if (destination instanceof FileError) {
      return err(destination);
    }

    const from = (source as { relative: string }).relative;
    const to = (destination as { relative: string }).relative;
    const result = this.files.rename(from, to);

    if (!result.ok) {
      return this.fail(sourcePath, result);
    }

    this.onChange([from, to]);

    return ok(undefined);
  }

  async createDir(
    path: string,
    options: { recursive?: boolean } | undefined,
    context?: Context,
  ): Promise<Result<void, FileError>> {
    const stop = aborted(context, path);

    if (stop) {
      return stop;
    }

    const resolved = this.resolve(path);

    // The folder itself and the read-only folder already exist.
    if (
      (resolved.kind === "folder" && resolved.relative === "") ||
      (resolved.kind === "readOnly" && options?.recursive)
    ) {
      return ok(undefined);
    }

    const target = this.writable(path);

    if (target instanceof FileError) {
      return err(target);
    }

    const result = this.files.createDir(
      (target as { relative: string }).relative,
      Boolean(options?.recursive),
    );

    return result.ok ? ok(undefined) : this.fail(path, result);
  }

  async remove(
    path: string,
    options: { recursive?: boolean; force?: boolean } | undefined,
    context?: Context,
  ): Promise<Result<void, FileError>> {
    const stop = aborted(context, path);

    if (stop) {
      return stop;
    }

    const target = this.writable(path);

    if (target instanceof FileError) {
      return err(target);
    }

    const relative = (target as { relative: string }).relative;
    const result = this.files.remove(relative, Boolean(options?.recursive));

    if (!result.ok) {
      return options?.force && result.code === "not_found"
        ? ok(undefined)
        : this.fail(path, result);
    }

    this.onChange([relative]);

    return ok(undefined);
  }

  // MARK: Unsupported on the device

  async watch(): Promise<Result<FileWatcher, FileError>> {
    return err(new FileError("not_supported", "Watching files is not supported on the device"));
  }

  async createTempDir(): Promise<Result<string, FileError>> {
    return err(new FileError("not_supported", "Temporary files are not supported on the device"));
  }

  async createTempFile(): Promise<Result<string, FileError>> {
    return err(new FileError("not_supported", "Temporary files are not supported on the device"));
  }

  async exec(): Promise<Result<ShellExecResult, ExecutionError>> {
    return err(new ExecutionError("shell_unavailable", "There is no shell on the device"));
  }

  async cleanup() {}
}

function fileInfo(path: string, info: NativeFileInfo): FileInfo {
  return {
    name: path.split("/").at(-1) ?? "",
    path,
    kind: info.kind,
    size: info.size,
    mtimeMs: info.mtimeMs,
  };
}

const encoder = new TextEncoder();
const encodeUTF8 = (text: string) => encoder.encode(text);

class MemoryTextLineReader implements TextLineReader {
  private position = 0;

  constructor(private readonly text: string) {}

  async readLine(): Promise<Result<TextLine | undefined, FileError>> {
    if (this.position >= this.text.length) {
      return ok(undefined);
    }

    const newline = this.text.indexOf("\n", this.position);

    if (newline === -1) {
      const text = this.text.slice(this.position);
      this.position = this.text.length;

      return ok({ text, terminated: false });
    }

    const text = this.text.slice(this.position, newline);
    this.position = newline + 1;

    return ok({ text, terminated: true });
  }

  async close() {}
}

class MemoryBinaryReader implements BinaryReader {
  private closed = false;

  constructor(
    private readonly fileInfo: FileInfo,
    private readonly bytes: Uint8Array,
  ) {}

  private refuse(context?: Context): Result<never, FileError> | undefined {
    return this.closed
      ? err(new FileError("invalid", "The reader is closed", this.fileInfo.path))
      : aborted(context, this.fileInfo.path);
  }

  async info(context?: Context): Promise<Result<FileInfo, FileError>> {
    return this.refuse(context) ?? ok(this.fileInfo);
  }

  async read(
    offset: number,
    length: number,
    context?: Context,
  ): Promise<Result<Uint8Array, FileError>> {
    const refused = this.refuse(context);

    if (refused) {
      return refused;
    }

    if (
      !Number.isSafeInteger(offset) ||
      !Number.isSafeInteger(length) ||
      offset < 0 ||
      length < 0
    ) {
      return err(new FileError("invalid", "Invalid byte range", this.fileInfo.path));
    }

    return ok(this.bytes.slice(offset, offset + length));
  }

  async scanLines(
    options: { startLine: number; endLine?: number },
    context?: Context,
  ): Promise<Result<LineScan, FileError>> {
    const refused = this.refuse(context);

    if (refused) {
      return refused;
    }

    let scanner: LineScanner;

    try {
      scanner = new LineScanner(options.startLine, options.endLine);
    } catch {
      return err(new FileError("invalid", "Invalid line range", this.fileInfo.path));
    }

    scanner.push(this.bytes);

    return ok(scanner.finish());
  }

  async close() {
    this.closed = true;
  }
}

class MemoryDirReader implements DirReader {
  private position = 0;
  private closed = false;

  constructor(
    private readonly entries: FileInfo[],
    private readonly current: (entry: FileInfo) => Promise<Result<FileInfo, FileError>>,
  ) {}

  async next(
    maxEntries: number,
    context?: Context,
  ): Promise<Result<{ entries: FileInfo[]; done: boolean }, FileError>> {
    if (this.closed) {
      return err(new FileError("invalid", "The reader is closed"));
    }

    if (!Number.isSafeInteger(maxEntries) || maxEntries <= 0) {
      return err(new FileError("invalid", "maxEntries must be a positive integer"));
    }

    const stop = aborted(context);

    if (stop) {
      return stop;
    }

    const page: FileInfo[] = [];

    while (page.length < maxEntries && this.position < this.entries.length) {
      const latest = await this.current(this.entries[this.position++]!);

      if (latest.ok) {
        page.push(latest.value);
      }
    }

    return ok({ entries: page, done: this.position >= this.entries.length });
  }

  async close() {
    this.closed = true;
  }
}
