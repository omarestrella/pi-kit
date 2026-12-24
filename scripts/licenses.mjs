// The license files of the npm packages inside a bundle. They ship beside it.
import { readdir, readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

// These packages publish no license file, so `licenses/` holds the one from their repository.
const fromRepository = {
  // https://github.com/earendil-works/pi/blob/v1.11.0/LICENSE
  "@earendil-works/chord": "earendil-works-pi.txt",
  "@earendil-works/pi-ai": "earendil-works-pi.txt",
  "@earendil-works/pi-codemode": "earendil-works-pi.txt",
  "@earendil-works/pi-durable": "earendil-works-pi.txt",
  "@earendil-works/pi-schema": "earendil-works-pi.txt",
  "@earendil-works/pi-telemetry": "earendil-works-pi.txt",
  // https://github.com/standard-webhooks/standard-webhooks/blob/main/libraries/javascript/LICENSE
  standardwebhooks: "standardwebhooks.txt",
};

/** Output file name to license text, for every package with code in the bundle. */
export async function bundledLicenses(metafile) {
  const packages = new Map();

  for (const output of Object.values(metafile.outputs)) {
    for (const [input, { bytesInOutput }] of Object.entries(output.inputs)) {
      const match = input.match(/^(.*node_modules\/((?:@[^/]+\/)?[^/]+))\//);

      if (match && bytesInOutput > 0) {
        packages.set(match[2], path.resolve(root, match[1]));
      }
    }
  }

  const licenses = new Map();

  for (const [name, directory] of [...packages].sort(([a], [b]) => (a < b ? -1 : 1))) {
    const published = (await readdir(directory)).find((file) => /^licen[cs]e/i.test(file));
    const file = published
      ? path.join(directory, published)
      : fromRepository[name] && path.join(root, "licenses", fromRepository[name]);

    if (!file) {
      throw new Error(`${name} has no license file. Add the one from its repository to licenses/.`);
    }

    const output = `LICENSE.${name.replace("@", "").replace("/", "-")}`;
    licenses.set(output, await readFile(file, "utf8"));

    // Code a package took from others, such as TypeBox's in pi-schema.
    const notices = path.join(directory, "THIRD_PARTY_NOTICES");

    for (const notice of await readdir(notices).catch(() => [])) {
      licenses.set(`${output}.${notice}`, await readFile(path.join(notices, notice), "utf8"));
    }
  }

  return licenses;
}
