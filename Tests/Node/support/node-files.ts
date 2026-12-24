import * as fs from "node:fs";
import * as nodePath from "node:path";
import type { NativeFileErrorCode, NativeFiles, NativeResult } from "../../../src/host/native";

const codes: Record<string, NativeFileErrorCode> = {
  ENOENT: "not_found",
  EACCES: "permission_denied",
  EPERM: "permission_denied",
  ENOTDIR: "not_directory",
  EISDIR: "is_directory",
  ENOTEMPTY: "invalid",
  EEXIST: "invalid",
};

/** The Swift bridge's behavior over Node's file system, for tests. */
export function nodeFiles(root: string): NativeFiles {
  const at = (path: string) => nodePath.join(root, path);
  const run = <T>(operation: () => T): NativeResult<T> => {
    try {
      return { ok: true, value: operation() };
    } catch (error) {
      const code = (error as NodeJS.ErrnoException).code ?? "";

      return { ok: false, code: codes[code] ?? "unknown", message: String(error) };
    }
  };

  const info = (path: string) => {
    const stat = fs.statSync(path);

    return {
      kind: stat.isDirectory() ? ("directory" as const) : ("file" as const),
      size: stat.isDirectory() ? 0 : stat.size,
      mtimeMs: stat.mtimeMs,
    };
  };

  const write = (path: string, data: string | Buffer) => {
    fs.mkdirSync(nodePath.dirname(at(path)), { recursive: true });
    fs.writeFileSync(at(path), data);

    return null;
  };

  return {
    info: (path) => run(() => info(at(path))),
    list: (path) =>
      run(() =>
        fs.readdirSync(at(path)).map((name) => ({ name, ...info(nodePath.join(at(path), name)) })),
      ),
    readText: (path) => run(() => fs.readFileSync(at(path), "utf8")),
    readBase64: (path) => run(() => fs.readFileSync(at(path)).toString("base64")),
    writeText: (path, text) => run(() => write(path, text)),
    writeBase64: (path, base64) => run(() => write(path, Buffer.from(base64, "base64"))),
    createDir: (path, recursive) =>
      run(() => {
        fs.mkdirSync(at(path), { recursive });

        return null;
      }),
    remove: (path, recursive) =>
      run(() => {
        if (!fs.existsSync(at(path))) {
          throw Object.assign(new Error(`${path} does not exist`), { code: "ENOENT" });
        }

        fs.rmSync(at(path), { recursive });

        return null;
      }),
    rename: (from, to) =>
      run(() => {
        fs.mkdirSync(nodePath.dirname(at(to)), { recursive: true });
        fs.renameSync(at(from), at(to));

        return null;
      }),
  };
}
