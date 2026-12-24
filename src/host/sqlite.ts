import type { SqliteDatabase, SqliteExecutor, SqliteValue } from "@earendil-works/chord/sqlite";
import type { NativeDatabase } from "./native";

const ignore = () => {};

/** Runs operations one at a time, in call order. */
class SerialQueue {
  private tail: Promise<unknown> = Promise.resolve();

  run<T>(operation: () => Promise<T>): Promise<T> {
    const result = this.tail.then(operation);
    this.tail = result.then(ignore, ignore);

    return result;
  }
}

/** Swift binds null, strings, numbers and booleans; pi-durable's storage uses nothing else. */
function rows(database: NativeDatabase, sql: string, values: SqliteValue[] = []) {
  if (values.some((value) => typeof value === "bigint" || value instanceof Uint8Array)) {
    throw new TypeError("PiKit's database does not bind bigint or blob parameters");
  }

  const result = database.rows(sql, values);

  if (!result.ok) {
    throw new Error(result.message);
  }

  return result.value;
}

class Executor implements SqliteExecutor {
  constructor(
    protected readonly database: NativeDatabase,
    private readonly guard: <T>(operation: () => Promise<T>) => Promise<T>,
  ) {}

  exec(sql: string) {
    return this.guard(async () => {
      rows(this.database, sql);
    });
  }

  run(sql: string, ...values: SqliteValue[]) {
    return this.guard(async () => {
      rows(this.database, sql, values);
    });
  }

  runCounted(sql: string, ...values: SqliteValue[]) {
    return this.guard(async () => {
      rows(this.database, sql, values);
      const [changed] = rows(this.database, "SELECT changes() AS count") as { count: number }[];

      return changed!.count;
    });
  }

  get<T extends object>(sql: string, ...values: SqliteValue[]) {
    return this.guard(async () => rows(this.database, sql, values)[0] as T | undefined);
  }

  all<T extends object>(sql: string, ...values: SqliteValue[]) {
    return this.guard(async () => rows(this.database, sql, values) as T[]);
  }
}

/**
 * chord's `SqliteDatabase` over the Swift one: what pi-durable's
 * `SqliteStorage` runs on. Every operation is serialized, and a transaction
 * holds the queue from BEGIN to COMMIT, like chord's Node adapter.
 */
export class SqliteAdapter extends Executor implements SqliteDatabase {
  private readonly queue: SerialQueue;
  private closed = false;

  constructor(database: NativeDatabase) {
    const queue = new SerialQueue();
    super(database, (operation) => queue.run(operation));
    this.queue = queue;
  }

  transaction<T>(callback: (transaction: SqliteExecutor) => Promise<T>): Promise<T> {
    return this.queue.run(async () => {
      rows(this.database, "BEGIN IMMEDIATE");
      const scope = { active: true };
      const transaction = new Executor(this.database, async (operation) => {
        if (!scope.active) {
          throw new Error("SQLite transaction handle is no longer active");
        }

        return operation();
      });

      try {
        const result = await callback(transaction);
        scope.active = false;
        rows(this.database, "COMMIT");

        return result;
      } catch (error) {
        scope.active = false;

        try {
          rows(this.database, "ROLLBACK");
        } catch (rollbackError) {
          throw new AggregateError(
            [error, rollbackError],
            "SQLite transaction failed and rollback failed",
          );
        }

        throw error;
      }
    });
  }

  close() {
    return this.queue.run(async () => {
      if (this.closed) {
        return;
      }

      this.closed = true;
      this.database.close();
    });
  }
}
