import {
  createRegistry,
  defineExtension,
  type Extension,
  type Harness,
} from "@earendil-works/pi-durable";
import { createToolSearchExtension } from "@earendil-works/pi-durable/tool-search";
import type { PiKitNative } from "../host/native";
import { applyPatchTool } from "../tools/apply-patch";
import { fileTools } from "../tools/file-tools";
import type { PiKitExtension, SwiftExtension } from "../wire";
import { SwiftContexts } from "./swift-context";
import { swiftExtension } from "./swift-extensions";

const builtIn: Record<PiKitExtension["builtIn"], () => Extension> = {
  files: () => defineExtension({ name: "files", tools: fileTools() }),
  patch: () => defineExtension({ name: "patch", tools: [applyPatchTool()] }),
  "tool-search": createToolSearchExtension,
};

/** A Pi registry whose extensions can be written in Swift. Their code asks one harness. */
export class SwiftRegistry {
  readonly pi = createRegistry();
  readonly contexts: SwiftContexts;

  constructor(native: Pick<PiKitNative, "runHandler" | "cancelCall">) {
    this.contexts = new SwiftContexts(native, this.pi);
  }

  /** Adds an extension, or replaces the one with its name. Its code runs from the next step on. */
  install(extension: SwiftExtension | PiKitExtension) {
    this.pi.install(
      "builtIn" in extension
        ? builtIn[extension.builtIn]()
        : swiftExtension(this.contexts, extension),
    );
  }

  uninstall(name: string) {
    this.pi.uninstall({ name });
  }

  serve(harness: Harness) {
    this.contexts.harness = harness;
  }

  /** A second harness would answer what the first one's extensions ask. */
  get isServing() {
    return this.contexts.harness !== undefined;
  }
}
