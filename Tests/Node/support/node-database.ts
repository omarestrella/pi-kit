import { DatabaseSync } from "node:sqlite";
import type { NativeDatabase } from "../../../src/host/native";

/** `AgentDatabase.swift`, over node:sqlite. */
export function nodeDatabase(path = ":memory:"): NativeDatabase {
  const database = new DatabaseSync(path);

  return {
    rows(sql, params) {
      try {
        return { ok: true, value: database.prepare(sql).all(...(params as never[])) as object[] };
      } catch (error) {
        return { ok: false, code: "unknown", message: String(error) };
      }
    },
    close: () => database.close(),
  };
}
