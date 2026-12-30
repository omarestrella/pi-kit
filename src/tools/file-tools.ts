import { arr, bool, int, obj, opt, str, union } from "@earendil-works/pi-schema";
import {
  defineTool,
  type ToolExecutionApi,
  type ToolRegistration,
} from "@earendil-works/pi-durable";
import { createEditTool, createReadTool, createWriteTool } from "@earendil-works/pi-durable/tools";
import type { Context } from "@earendil-works/chord/context";
import { getOrThrow } from "@earendil-works/pi-durable/env";
import { FolderExecutionEnv, WORKSPACE_ROOT } from "../host/folder-env";

const defaultLimit = 200;
const maxGrepBytes = 1024 * 1024;

const page = {
  limit: opt(int({ minimum: 1, maximum: 1000 })),
  offset: opt(int({ minimum: 0 })),
};

const globs = opt(union([str(), arr(str())]));

/** `*` stays in one segment, `**` crosses directories, `?` is one character. */
export function globPattern(glob: string): RegExp {
  let source = "";

  for (let index = 0; index < glob.length; index++) {
    const character = glob[index]!;

    if (character === "*" && glob[index + 1] === "*") {
      const slash = glob[index + 2] === "/";
      source += slash ? "(?:.*/)?" : ".*";
      index += slash ? 2 : 1;
    } else if (character === "*") {
      source += "[^/]*";
    } else if (character === "?") {
      source += "[^/]";
    } else {
      source += character.replace(/[.+^${}()|[\]\\]/g, "\\$&");
    }
  }

  return new RegExp(`^${source}$`);
}

const patterns = (value: string | string[] | undefined) =>
  (value === undefined ? [] : Array.isArray(value) ? value : [value]).map(globPattern);

/** An excluded directory hides everything below it. */
const excluded = (path: string, exclude: RegExp[]) => {
  const parts = path.split("/");

  return parts.some((_, index) => {
    const prefix = parts.slice(0, index + 1).join("/");

    return exclude.some((pattern) => pattern.test(prefix) || pattern.test(`${prefix}/`));
  });
};

const text = (value: string) => ({ output: [{ type: "text" as const, text: value }] });
const failure = (value: string) => ({ ...text(value), isError: true });

function paged<T>(items: T[], limit = defaultLimit, offset = 0) {
  const slice = items.slice(offset, offset + limit);
  const next = offset + slice.length < items.length ? offset + slice.length : undefined;

  return { slice, note: next === undefined ? "" : `\n(more results: offset ${next})` };
}

export function folder({ env }: Pick<ToolExecutionApi, "env">) {
  if (!(env instanceof FolderExecutionEnv)) {
    throw new Error("The harness has no folder to work in");
  }

  return env;
}

/**
 * The folder's file tools: pi-durable's read, write and edit, and ls, find,
 * grep and delete over a whole folder.
 * Every path goes through the harness's environment, which confines it to the folder.
 */
export function fileTools(): ToolRegistration[] {
  const listing = async (env: FolderExecutionEnv, path: string, context: Context) =>
    getOrThrow(await env.listFiles(path, { hidden: true }, context)).entries;

  const ls = defineTool({
    name: "ls",
    description:
      "List entries in a workspace directory with file sizes and modification times. Use limit and offset to page through large directories.",
    parameters: obj(
      {
        path: str({ description: "Directory to list, e.g. /workspace/src." }),
        ...page,
      },
      { open: true },
    ),
    replay: "safe",
    execute: async ({ path, limit, offset }, api, context) => {
      const env = folder(api);
      const entries = await env.listDir(path, context);

      if (!entries.ok) {
        return failure(entries.error.message);
      }

      const { slice, note } = paged(entries.value, limit, offset);

      return text(
        slice
          .map((entry) =>
            entry.kind === "directory" ? `${entry.name}/` : `${entry.name} (${entry.size} bytes)`,
          )
          .join("\n") + note || "(empty directory)",
      );
    },
  });

  const find = defineTool({
    name: "find",
    description:
      "Find files and directories matching a glob. * stays within one path segment, ** crosses directories, and ? matches one character.",
    parameters: obj(
      {
        path: opt(str({ description: "Directory to search. Defaults to /workspace." })),
        pattern: str({ description: 'Glob relative to path, e.g. "**/*.ts".' }),
        exclude: globs,
        ...page,
      },
      { open: true },
    ),
    replay: "safe",
    execute: async ({ path, pattern, exclude, limit, offset }, api, context) => {
      const env = folder(api);
      const match = globPattern(pattern);
      const skip = patterns(exclude);
      const entries = (await listing(env, path ?? WORKSPACE_ROOT, context)).filter(
        (entry) => match.test(entry.path) && !excluded(entry.path, skip),
      );

      const { slice, note } = paged(entries, limit, offset);

      return text(
        slice
          .map((entry) => (entry.kind === "directory" ? `${entry.path}/` : entry.path))
          .join("\n") + note || "No matches.",
      );
    },
  });

  const grep = defineTool({
    name: "grep",
    description:
      "Search workspace text with a literal string or regular expression. Results include paths and line numbers and can include surrounding lines.",
    parameters: obj(
      {
        path: opt(str({ description: "File or directory to search. Defaults to /workspace." })),
        query: str({ description: "Literal string or regular expression." }),
        include: globs,
        exclude: globs,
        regex: opt(bool()),
        ignoreCase: opt(bool()),
        context: opt(int({ minimum: 0, maximum: 10 })),
        ...page,
      },
      { open: true },
    ),
    replay: "safe",
    execute: async (args, api, context) => {
      const env = folder(api);
      const root = args.path ?? WORKSPACE_ROOT;
      const info = await env.fileInfo(root, context);

      if (!info.ok) {
        return failure(info.error.message);
      }

      let matcher: RegExp;

      try {
        matcher = new RegExp(
          args.regex ? args.query : args.query.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"),
          args.ignoreCase ? "i" : "",
        );
      } catch (error) {
        return failure(`Invalid regular expression: ${(error as Error).message}`);
      }

      const include = patterns(args.include);
      const skip = patterns(args.exclude);
      const files =
        info.value.kind === "file"
          ? [{ path: info.value.name, absolute: info.value.path }]
          : (await listing(env, root, context))
              .filter(
                (entry) =>
                  entry.kind === "file" &&
                  !excluded(entry.path, skip) &&
                  (!include.length || include.some((pattern) => pattern.test(entry.path))),
              )
              .map((entry) => ({
                path: entry.path,
                absolute: `${root.replace(/\/$/, "")}/${entry.path}`,
              }));

      const around = args.context ?? 0;
      const matches: string[] = [];

      for (const file of files) {
        const size = await env.fileInfo(file.absolute, context);

        if (!size.ok || size.value.size > maxGrepBytes) {
          continue;
        }

        const contents = await env.readTextFile(file.absolute, context);

        if (!contents.ok || contents.value.includes("\u0000")) {
          continue;
        }

        const lines = contents.value.split("\n");

        lines.forEach((line, index) => {
          if (!matcher.test(line)) {
            return;
          }

          if (!around) {
            matches.push(`${file.path}:${index + 1}: ${line}`);

            return;
          }

          const from = Math.max(0, index - around);
          const block = lines
            .slice(from, index + around + 1)
            .map(
              (value, offset) =>
                `${file.path}:${from + offset + 1}${from + offset === index ? ":" : "-"} ${value}`,
            );

          matches.push(block.join("\n"));
        });
      }

      const { slice, note } = paged(matches, args.limit, args.offset);

      return text(slice.join(around ? "\n--\n" : "\n") + note || "No matches.");
    },
  });

  const remove = defineTool({
    name: "delete",
    description:
      "Delete a file or directory. Set recursive to true to remove a non-empty directory.",
    parameters: obj(
      {
        path: str({ description: "The file or directory to delete." }),
        recursive: opt(bool()),
      },
      { open: true },
    ),
    replay: "unsafe",
    execute: async ({ path, recursive }, api, context) => {
      const env = folder(api);
      const result = await env.remove(path, { recursive, force: true }, context);

      return result.ok ? text(`Deleted ${path}`) : failure(result.error.message);
    },
  });

  return [
    createReadTool(),
    createWriteTool(),
    createEditTool(),
    ls,
    find,
    grep,
    remove,
  ] as ToolRegistration[];
}
