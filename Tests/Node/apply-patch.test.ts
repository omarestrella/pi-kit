import * as fs from "node:fs";
import * as os from "node:os";
import * as nodePath from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { FolderExecutionEnv } from "../../src/host/folder-env";
import { applyPatchTool } from "../../src/tools/apply-patch";
import { nodeFiles } from "./support/node-files";

let root: string;

beforeEach(() => {
  root = fs.mkdtempSync(nodePath.join(os.tmpdir(), "pi-kit-patch-"));
});

afterEach(() => fs.rmSync(root, { recursive: true, force: true }));

function write(path: string, text: string) {
  fs.mkdirSync(nodePath.dirname(nodePath.join(root, path)), { recursive: true });
  fs.writeFileSync(nodePath.join(root, path), text);
}

const read = (path: string) => fs.readFileSync(nodePath.join(root, path), "utf8");

async function apply(...lines: string[]) {
  const env = new FolderExecutionEnv(nodeFiles(root), { hiddenNames: [".git"] });
  const patch = ["*** Begin Patch", ...lines, "*** End Patch"].join("\n");
  const result = await applyPatchTool().execute(
    { patch } as never,
    { env } as never,
    BACKGROUND_CONTEXT,
  );

  return (result as { output: { text: string }[] }).output[0]!.text;
}

describe("apply_patch", () => {
  it("adds, updates, moves and deletes files together", async () => {
    write("src/app.ts", "one\ntwo\nthree\n");
    write("src/old.ts", "keep\nchange\n");
    write("src/unused.ts", "x\n");

    const summary = await apply(
      "*** Add File: src/new/file.ts",
      "+first",
      "+",
      "+last",
      "*** Update File: src/app.ts",
      "@@",
      " one",
      "-two",
      "+2",
      " three",
      "*** Update File: /workspace/src/old.ts",
      "*** Move to: src/moved.ts",
      "@@",
      " keep",
      "-change",
      "+changed",
      "*** Delete File: src/unused.ts",
    );

    expect(read("src/new/file.ts")).toBe("first\n\nlast\n");
    expect(read("src/app.ts")).toBe("one\n2\nthree\n");
    expect(read("src/moved.ts")).toBe("keep\nchanged\n");
    expect(fs.readdirSync(nodePath.join(root, "src")).sort()).toEqual([
      "app.ts",
      "moved.ts",
      "new",
    ]);

    expect(summary).toBe(
      "Changed files:\nA src/new/file.ts\nM src/app.ts\nR /workspace/src/old.ts -> src/moved.ts\nD src/unused.ts",
    );
  });

  it("finds repeated lines by their anchor, and later changes after earlier ones", async () => {
    write(
      "a.ts",
      "class A {\n  run() {\n    go();\n  }\n}\nclass B {\n  run() {\n    go();\n  }\n}\n",
    );

    await apply(
      "*** Update File: a.ts",
      "@@ class B {",
      "@@   run() {",
      "-    go();",
      "+    stop();",
      "@@",
      "   }",
      "+  // the end",
      " }",
    );

    expect(read("a.ts")).toBe(
      "class A {\n  run() {\n    go();\n  }\n}\nclass B {\n  run() {\n    stop();\n  }\n  // the end\n}\n",
    );
  });

  it("adds lines under an anchor, or at the end without one", async () => {
    write("a.txt", "one\ntwo\n");

    await apply("*** Update File: a.txt", "@@ one", "+one and a half", "@@", "+three");

    expect(read("a.txt")).toBe("one\none and a half\ntwo\nthree\n");
  });

  it("changes the last of several matches at the end of the file", async () => {
    write("a.txt", "x\ny\nx");

    await apply("*** Update File: a.txt", "@@", "-x", "+z", "*** End of File");

    expect(read("a.txt")).toBe("x\ny\nz");
  });

  it("matches lines whose spaces and quotes differ, and keeps the file's own", async () => {
    write("a.txt", "  say “hi”  \r\nold\r\n");

    await apply("*** Update File: a.txt", "@@", ' say "hi"', "-old", "+new");

    expect(read("a.txt")).toBe("  say “hi”  \r\nnew\r\n");
  });

  it("changes nothing when one part doesn't apply, and says which", async () => {
    write("a.txt", "one\n");

    const failed = apply(
      "*** Add File: b.txt",
      "+new",
      "*** Update File: a.txt",
      "@@",
      "-missing",
      "+x",
    );

    await expect(failed).rejects.toThrow("a.txt does not have these lines:\nmissing");
    expect(fs.readdirSync(root)).toEqual(["a.txt"]);
  });

  it("stays in the folder", async () => {
    await expect(apply("*** Add File: ../outside.txt", "+x")).rejects.toThrow("outside");
    await expect(apply("*** Add File: .git/config", "+x")).rejects.toThrow("outside");
  });
});
