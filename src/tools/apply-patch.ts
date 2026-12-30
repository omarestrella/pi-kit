import { obj, str } from "@earendil-works/pi-schema";
import { defineTool, type ToolRegistration } from "@earendil-works/pi-durable";
import { getOrThrow } from "@earendil-works/pi-durable/env";
import { folder } from "./file-tools";

// The patch format OpenAI trains its models on:
// https://developers.openai.com/api/docs/guides/tools-apply-patch

/** Codex's grammar, which OpenAI's models are held to while they write a patch. */
const grammar = `start: begin_patch hunk+ end_patch
begin_patch: "*** Begin Patch" LF
end_patch: "*** End Patch" LF?

hunk: add_hunk | delete_hunk | update_hunk
add_hunk: "*** Add File: " filename LF add_line+
delete_hunk: "*** Delete File: " filename LF
update_hunk: "*** Update File: " filename LF change_move? change?

filename: /(.+)/
add_line: "+" /(.*)/ LF -> line

change_move: "*** Move to: " filename LF
change: (change_context | change_line)+ eof_line?
change_context: ("@@" | "@@ " /(.+)/) LF
change_line: ("+" | "-" | " ") /(.*)/ LF
eof_line: "*** End of File" LF

%import common.LF
`;

const description = `Add, update, move and delete files with one patch. Nothing changes unless all of it applies.

*** Begin Patch
*** Add File: src/new.txt
+Every line of a new file starts with +
*** Update File: src/old.txt
*** Move to: src/renamed.txt
@@ a whole line above the change, when the lines below are not unique
 an unchanged line
-a removed line
+an added line
 an unchanged line
*** Delete File: src/unused.txt
*** End Patch

An update starts each change with @@ and needs about 3 unchanged lines before and after it. Changes to a file come in its order. "Move to" is optional. Adding a file that exists replaces it.`;

type Line = { kind: " " | "+" | "-"; text: string };

/** One place in a file that changes. */
type Change = {
  /** Lines to find first, each after the one before. */
  anchors: string[];
  lines: Line[];
  atEnd: boolean;
};

export type FilePatch =
  | { kind: "add"; path: string; content: string }
  | { kind: "delete"; path: string }
  | { kind: "update"; path: string; moveTo?: string; changes: Change[] };

// MARK: Reading a patch

export function parsePatch(patch: string): FilePatch[] {
  const lines = patch.trim().split(/\r?\n/);

  if (lines.shift()?.trim() !== "*** Begin Patch") {
    throw new Error('The patch must start with "*** Begin Patch".');
  }

  if (lines.pop()?.trim() !== "*** End Patch") {
    throw new Error('The patch must end with "*** End Patch".');
  }

  const files: FilePatch[] = [];
  let next = 0;

  /** The rest of the next line, if it is the marker's. */
  const take = (marker: string) => {
    const line = lines[next]?.trim();

    if (!line?.startsWith(`*** ${marker}: `)) {
      return undefined;
    }

    next += 1;

    return line.slice(marker.length + 6).trim();
  };

  while (next < lines.length) {
    const added = take("Add File");

    if (added !== undefined) {
      let content = "";

      while (lines[next]?.startsWith("+")) {
        content += `${lines[next]!.slice(1)}\n`;
        next += 1;
      }

      files.push({ kind: "add", path: added, content });
      continue;
    }

    const deleted = take("Delete File");

    if (deleted !== undefined) {
      files.push({ kind: "delete", path: deleted });
      continue;
    }

    const updated = take("Update File");

    if (updated === undefined) {
      throw new Error(`This line of the patch is in no file: ${lines[next]}`);
    }

    const moveTo = take("Move to");
    const changes: Change[] = [];

    while (next < lines.length && !/^\s*\*\*\* (Add|Delete|Update) File: /.test(lines[next]!)) {
      const change: Change = { anchors: [], lines: [], atEnd: false };

      for (; lines[next]?.startsWith("@@"); next += 1) {
        const anchor = lines[next]!.slice(2).replace(/^ /, "");

        if (anchor.trim()) {
          change.anchors.push(anchor);
        }
      }

      for (; next < lines.length; next += 1) {
        const line = lines[next]!;
        const kind = line === "" ? " " : line[0]!;

        if (kind !== " " && kind !== "+" && kind !== "-") {
          break;
        }

        change.lines.push({ kind, text: line.slice(1) });
      }

      if (lines[next]?.trim() === "*** End of File") {
        change.atEnd = true;
        next += 1;
      }

      if (!change.lines.length) {
        throw new Error(
          `A change to ${updated} has no lines${next < lines.length ? ` before: ${lines[next]}` : ""}`,
        );
      }

      changes.push(change);
    }

    if (!changes.length && moveTo === undefined) {
      throw new Error(`The patch changes nothing in ${updated}.`);
    }

    files.push({
      kind: "update",
      path: updated,
      ...(moveTo === undefined ? {} : { moveTo }),
      changes,
    });
  }

  if (!files.length) {
    throw new Error("The patch has no files.");
  }

  return files;
}

// MARK: Changing a file

const plain = (line: string) =>
  line
    .trim()
    .replace(/[\u2010-\u2015\u2212]/g, "-")
    .replace(/[\u2018-\u201B]/g, "'")
    .replace(/[\u201C-\u201F]/g, '"')
    .replace(/[\u00A0\u2002-\u200A\u202F\u205F\u3000]/g, " ");

/** How closely lines have to match, strictest first, as in Codex. */
const readings = [
  (line: string) => line,
  (line: string) => line.trimEnd(),
  (line: string) => line.trim(),
  plain,
];

/** Where `wanted` starts in `lines`, at `from` or later, or -1. */
function find(lines: string[], wanted: string[], from: number): number {
  for (const read of readings) {
    const target = wanted.map(read);

    for (let start = from; start + target.length <= lines.length; start++) {
      if (target.every((line, index) => read(lines[start + index]!) === line)) {
        return start;
      }
    }
  }

  return -1;
}

/** `content` with the changes made. Unchanged lines and line endings stay as they are. */
export function applyChanges(content: string, changes: readonly Change[], path: string): string {
  const lines = content.split("\n");
  // The text after the last line break, which is not a line when it is empty.
  const ending = lines.at(-1) === "" ? lines.pop()! : undefined;
  const carriage = lines.length > 0 && lines.every((line) => line.endsWith("\r")) ? "\r" : "";
  const output: string[] = [];
  const appended: string[] = [];
  let position = 0;

  for (const { anchors, lines: changed, atEnd } of changes) {
    let from = position;

    for (const anchor of anchors) {
      const found = find(lines, [anchor], from);

      if (found < 0) {
        throw new Error(`${path} has no line "${anchor}" after line ${from}.`);
      }

      from = found + 1;
    }

    let patch = changed;
    let wanted = patch.filter(({ kind }) => kind !== "+").map(({ text }) => text);

    // Lines to add with nothing around them go under the anchor, or else at the end.
    if (!wanted.length && !anchors.length) {
      appended.push(...patch.map(({ text }) => text + carriage));
      continue;
    }

    const search = () => {
      const end = atEnd ? find(lines, wanted, Math.max(from, lines.length - wanted.length)) : -1;

      return end < 0 ? find(lines, wanted, from) : end;
    };

    let start = search();

    // An empty last line can stand for the line break the file ends with.
    if (start < 0 && wanted.length > 1 && wanted.at(-1) === "") {
      const last = patch.findLastIndex(({ kind }) => kind !== "+");
      patch = patch.filter((_, index) => index !== last);
      wanted = wanted.slice(0, -1);
      start = search();
    }

    if (start < 0) {
      throw new Error(
        `${path} does not have these lines${from ? ` after line ${from}` : ""}:\n${wanted.join("\n")}`,
      );
    }

    output.push(...lines.slice(position, start));
    position = start;

    for (const { kind, text } of patch) {
      if (kind === "+") {
        output.push(text + carriage);
      } else {
        if (kind === " ") {
          output.push(lines[position]!);
        }

        position += 1;
      }
    }
  }

  output.push(...lines.slice(position), ...appended);

  return output.join("\n") + (output.length && ending !== undefined ? "\n" : "");
}

// MARK: The tool

/** OpenAI's `apply_patch`, for its models to use in place of `write`, `edit` and `delete`. */
export function applyPatchTool(): ToolRegistration {
  return defineTool({
    name: "apply_patch",
    description,
    parameters: obj({ patch: str({ description: "The whole patch." }) }),
    // Models without grammar tools get a function with this one argument.
    constrainedSampling: { type: "grammar", variants: { openai_lark: grammar } },
    replay: "unsafe",
    // What the model calls next in the same response sees the changed files.
    executionMode: "sequential",
    execute: async ({ patch }, api, context) => {
      const env = folder(api);
      /** What each file will hold, by its absolute path. Without text, it goes away. */
      const results = new Map<string, { path: string; text?: string }>();
      const summary: string[] = [];

      const locate = async (path: string) => getOrThrow(await env.absolutePath(path));

      const read = async (path: string) => {
        const result = results.get(await locate(path));

        if (!result) {
          return getOrThrow(await env.readTextFile(path, context));
        }

        if (result.text === undefined) {
          throw new Error(`The patch already removed ${path}.`);
        }

        return result.text;
      };

      for (const file of parsePatch(patch)) {
        const absolute = await locate(file.path);

        if (file.kind === "add") {
          results.set(absolute, { path: file.path, text: file.content });
          summary.push(`A ${file.path}`);
        } else if (file.kind === "delete") {
          const info = getOrThrow(await env.fileInfo(file.path, context));

          if (info.kind === "directory") {
            throw new Error(`${file.path} is a directory. Delete its files instead.`);
          }

          results.set(absolute, { path: file.path });
          summary.push(`D ${file.path}`);
        } else {
          const text = applyChanges(await read(file.path), file.changes, file.path);

          if (file.moveTo === undefined) {
            results.set(absolute, { path: file.path, text });
            summary.push(`M ${file.path}`);
          } else {
            results.set(absolute, { path: file.path });
            results.set(await locate(file.moveTo), { path: file.moveTo, text });
            summary.push(`R ${file.path} -> ${file.moveTo}`);
          }
        }
      }

      for (const { path, text } of results.values()) {
        getOrThrow(
          text === undefined
            ? await env.remove(path, { force: true }, context)
            : await env.writeFile(path, text, context),
        );
      }

      return { output: [{ type: "text", text: `Changed files:\n${summary.join("\n")}` }] };
    },
  }) as ToolRegistration;
}
