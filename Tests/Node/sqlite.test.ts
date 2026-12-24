import { describe, expect, it } from "vitest";
import { registerStorageConformance } from "@earendil-works/pi-durable/testing";
import { SqliteStorage } from "@earendil-works/pi-durable/storage/sqlite";
import { SqliteAdapter } from "../../src/host/sqlite";
import { nodeDatabase } from "./support/node-database";

registerStorageConformance(
  { describe, expect, it },
  "SqliteStorage on SqliteAdapter",
  async (use) => {
    const adapter = new SqliteAdapter(nodeDatabase());

    try {
      await use(await SqliteStorage.open(adapter));
    } finally {
      await adapter.close();
    }
  },
);

describe("SqliteAdapter", () => {
  it("counts the rows a statement changed", async () => {
    const adapter = new SqliteAdapter(nodeDatabase());
    await adapter.exec("CREATE TABLE items (id INTEGER PRIMARY KEY) STRICT");

    expect(await adapter.runCounted("INSERT INTO items (id) VALUES (?), (?)", 1, 2)).toBe(2);
    expect(await adapter.runCounted("DELETE FROM items WHERE id = ?", 3)).toBe(0);
    await adapter.transaction(async (transaction) => {
      expect(await transaction.runCounted("DELETE FROM items WHERE id = ?", 1)).toBe(1);
    });
  });

  it("rolls back a failed transaction", async () => {
    const adapter = new SqliteAdapter(nodeDatabase());
    await adapter.exec("CREATE TABLE items (id INTEGER PRIMARY KEY) STRICT");

    await expect(
      adapter.transaction(async (transaction) => {
        await transaction.run("INSERT INTO items (id) VALUES (?)", 1);

        throw new Error("stop");
      }),
    ).rejects.toThrow("stop");

    expect(await adapter.all("SELECT id FROM items")).toEqual([]);
    expect(await adapter.get("SELECT id FROM items")).toBeUndefined();
  });
});
