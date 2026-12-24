import { defineConfig } from "vitest/config";

export default defineConfig({
  test: { include: ["Tests/Node/**/*.test.ts"] },
});
