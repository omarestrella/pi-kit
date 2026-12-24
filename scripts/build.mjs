// Bundles Pi and its bridge into one classic script for JavaScriptCore, and copies
// the licenses of the packages inside it.
// Installing the npm packages runs this; git ignores what it writes.
import { build } from "esbuild";
import { mkdir, readdir, readFile, rm, writeFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import path from "node:path";
import { bundledLicenses } from "./licenses.mjs";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const resources = path.join(root, "Sources/PiKit/Resources");

const result = await build({
  // Module paths in the output are relative to this, so pin it for the same bytes from any cwd.
  absWorkingDir: root,
  entryPoints: [path.join(root, "src/index.ts")],
  bundle: true,
  write: false,
  format: "iife",
  platform: "browser",
  // JavaScriptCore on iOS 27 and macOS 27.
  target: "safari27",
  legalComments: "inline",
  minify: false,
  metafile: true,
  logLevel: "warning",
});

const output = result.outputFiles[0].text;
const licenses = await bundledLicenses(result.metafile);
const files = new Map([["pi-kit.js", output]]);

for (const [name, text] of licenses) {
  files.set(`licenses/${name}`, text);
}

const present = await readdir(path.join(resources, "licenses")).catch(() => []);
const removed = present.filter((name) => !licenses.has(name));
// Unchanged files keep their dates, so Xcode has nothing to copy again.
const changed = [];

for (const [file, text] of files) {
  if ((await readFile(path.join(resources, file), "utf8").catch(() => undefined)) !== text) {
    changed.push(file);
  }
}

await mkdir(path.join(resources, "licenses"), { recursive: true });

for (const name of removed) {
  await rm(path.join(resources, "licenses", name));
}

for (const file of changed) {
  await writeFile(path.join(resources, file), files.get(file));
}

console.log(
  `pi-kit.js: ${(Buffer.byteLength(output) / 1024).toFixed(0)} KiB, ${licenses.size} licenses`,
);
