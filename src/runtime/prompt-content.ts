import { decodeBase64 } from "../host/base64";
import type { Content } from "../wire";

const maxImageBytes = 16 * 1024 * 1024;

const signatures: Record<string, (bytes: Uint8Array) => boolean> = {
  "image/png": (bytes) => [0x89, 0x50, 0x4e, 0x47].every((value, index) => bytes[index] === value),
  "image/jpeg": (bytes) => bytes[0] === 0xff && bytes[1] === 0xd8,
  "image/webp": (bytes) =>
    String.fromCharCode(...bytes.subarray(0, 4)) === "RIFF" &&
    String.fromCharCode(...bytes.subarray(8, 12)) === "WEBP",
};

/** Refuses images a provider would reject, before the prompt is saved. */
export function checkImages(content: readonly Content[]) {
  let total = 0;

  for (const part of content) {
    if (part.type !== "image") {
      continue;
    }

    const bytes = decodeBase64(part.data);
    total += bytes.length;

    if (total > maxImageBytes) {
      throw new Error("Prompt images exceed the 16 MiB total limit");
    }

    if (!signatures[part.mimeType]?.(bytes)) {
      throw new Error(`A prompt image is not ${part.mimeType} content`);
    }
  }
}
