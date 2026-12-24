import * as fs from "node:fs";
import * as os from "node:os";
import * as nodePath from "node:path";
import { describe, expect, it } from "vitest";
import { createEnvConformance, createExpectAssertions } from "@earendil-works/pi-durable/testing";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { FolderExecutionEnv } from "../../src/host/folder-env";
import { nodeFiles } from "./support/node-files";

function withFolder<T>(use: (env: FolderExecutionEnv, root: string) => Promise<T>) {
  const root = fs.mkdtempSync(nodePath.join(os.tmpdir(), "pi-kit-env-"));

  return use(
    new FolderExecutionEnv(nodeFiles(root), {
      readOnlyFolder: { path: ".app/skills", files: { "building/SKILL.md": "# Building\n" } },
      hiddenNames: [".git", ".app"],
    }),
    root,
  ).finally(() => fs.rmSync(root, { recursive: true, force: true }));
}

/**
 * The device has no shell, file watching or symbolic links, and these tests
 * hide .git from the agent, so those cases do not apply.
 */
const unsupported = /\bexec\b|\bwatch\b|symlink|symbolic link|git ignores/;

describe("FolderExecutionEnv conformance", () => {
  const cases = createEnvConformance({
    assertions: createExpectAssertions(expect),
    withEnv: (use) => withFolder((env) => use(env)),
    symlinks: false,
    listFiles: true,
  });

  for (const testCase of cases.filter((testCase) => !unsupported.test(testCase.name))) {
    it(testCase.name, testCase.run, testCase.timeoutMs);
  }
});

describe("FolderExecutionEnv on a folder", () => {
  const context = BACKGROUND_CONTEXT;

  it("serves the app's own files read-only", () =>
    withFolder(async (env) => {
      expect(await env.readTextFile(".app/skills/building/SKILL.md", context)).toEqual({
        ok: true,
        value: "# Building\n",
      });

      const write = await env.writeFile(".app/skills/building/SKILL.md", "x", context);
      expect(write.ok).toBe(false);
    }));

  it("hides and refuses the names the app keeps for itself", () =>
    withFolder(async (env, root) => {
      fs.mkdirSync(nodePath.join(root, ".git"));
      fs.writeFileSync(nodePath.join(root, ".git", "HEAD"), "ref");
      fs.writeFileSync(nodePath.join(root, "App.tsx"), "app");

      const names = await env.listDir(".", context);
      expect(names.ok && names.value.map((entry) => entry.name)).toEqual(["App.tsx"]);
      expect((await env.readTextFile(".git/HEAD", context)).ok).toBe(false);
      expect((await env.writeFile("../outside.txt", "x", context)).ok).toBe(false);
    }));

  it("flushes only directories as directories", () =>
    withFolder(async (env) => {
      await env.writeFile("src/App.tsx", "app", context);

      expect(await env.flushDir("src", context)).toEqual({ ok: true, value: undefined });
      expect(await env.flushDir("src/App.tsx", context)).toMatchObject({
        ok: false,
        error: { code: "not_directory" },
      });
    }));

  it("reports the files it changes", async () => {
    const root = fs.mkdtempSync(nodePath.join(os.tmpdir(), "pi-kit-env-"));
    const changed: string[][] = [];
    const env = new FolderExecutionEnv(nodeFiles(root), {
      onChange: (paths) => changed.push(paths),
    });

    await env.writeFile("src/App.tsx", "app", context);
    await env.renameFile("src/App.tsx", "src/Main.tsx", context);
    await env.remove("src/Main.tsx", undefined, context);
    fs.rmSync(root, { recursive: true, force: true });

    expect(changed).toEqual([["src/App.tsx"], ["src/App.tsx", "src/Main.tsx"], ["src/Main.tsx"]]);
  });
});
