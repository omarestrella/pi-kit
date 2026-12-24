import type { WatchHandle } from "@earendil-works/pi-durable";
import type { TranscriptRow, TranscriptUpdate } from "../wire";
import { transcriptRows, type ToolLabels, type TranscriptSource } from "./transcript-rows";

type Projection = ReturnType<typeof transcriptRows>;

type Feed = {
  watch: WatchHandle<TranscriptSource>;
  current: Projection;
  sent: Map<string, string>;
  /** Rows for the stored entries before the watched view's first one. */
  earlier: TranscriptRow[];
  /** The first entry the watched view still holds. */
  firstEntryId?: number;
};

/** The watched view holds only the recent part of the conversation; storage keeps the rest. */
function firstEntryId(source: TranscriptSource) {
  return source.entries.length ? Math.min(...source.entries.map((entry) => entry.id)) : undefined;
}

/**
 * The whole conversation: the stored rows before the view, then the view's. The view can start
 * between a tool call and its result, so the result's row takes the call's place and subject.
 */
function withEarlier(earlier: readonly TranscriptRow[], live: Projection): Projection {
  const liveRows = new Map(live.rows.map((row) => [row.id, row]));
  const earlierIds = new Set(earlier.map((row) => row.id));

  const before = earlier.map((row) => {
    const current = liveRows.get(row.id);

    return row.kind === "tool" && current?.kind === "tool" && row.subject
      ? { subject: row.subject, ...current }
      : (current ?? row);
  });

  return { ...live, rows: [...before, ...live.rows.filter((row) => !earlierIds.has(row.id))] };
}

/**
 * One Pi watch per watched conversation. Each commit is projected once and
 * only the rows it changed are sent. Pi's view
 * holds only the recent part of the conversation, so the rows before it come
 * from storage: clients always receive the whole conversation.
 */
export class ConversationFeeds {
  private readonly feeds = new Map<string, Promise<Feed>>();

  constructor(
    private readonly open: (conversationId: string) => Promise<WatchHandle<TranscriptSource>>,
    private readonly earlierRows: (
      conversationId: string,
      beforeEntryId: number,
    ) => Promise<TranscriptRow[]>,
    private readonly send: (update: TranscriptUpdate) => void,
    private readonly labels?: ToolLabels,
  ) {}

  /** Send the whole transcript, starting the feed if needed. */
  async watch(conversationId: string) {
    const existing = this.feeds.get(conversationId);

    if (!existing) {
      await this.start(conversationId);

      return;
    }

    const feed = await existing;
    this.send(this.reset(conversationId, feed.current));
  }

  /** A new feed resets the conversation's rows. */
  start(conversationId: string) {
    const existing = this.feeds.get(conversationId);

    if (existing) {
      return existing;
    }

    const starting = this.open(conversationId).then(async (watch) => {
      const first = firstEntryId(watch.value);
      const earlier = first === undefined ? [] : await this.earlierRows(conversationId, first);
      const current = withEarlier(earlier, transcriptRows(watch.value, this.labels));
      const feed: Feed = {
        watch,
        current,
        sent: this.fingerprints(current.rows),
        earlier,
        firstEntryId: first,
      };

      this.send(this.reset(conversationId, current));
      // Pi delivers one value at a time, so loading earlier rows never overlaps the next commit.
      watch.start(async (call) => {
        if (call.kind === "value") {
          await this.advance(conversationId, feed, call.value);
        }
      });

      void watch.closed.then(() => {
        if (this.feeds.get(conversationId) === starting) {
          this.feeds.delete(conversationId);
        }
      });

      return feed;
    });

    this.feeds.set(conversationId, starting);
    starting.catch(() => this.feeds.delete(conversationId));

    return starting;
  }

  async release(conversationId: string) {
    const feed = this.feeds.get(conversationId);
    this.feeds.delete(conversationId);
    await (await feed?.catch(() => undefined))?.watch.stop();
  }

  async close() {
    await Promise.allSettled([...this.feeds.keys()].map((id) => this.release(id)));
  }

  private async advance(conversationId: string, feed: Feed, value: TranscriptSource) {
    const first = firstEntryId(value);

    // The view's start moved forward; the entries it passed stay in storage.
    if (first !== undefined && first !== feed.firstEntryId) {
      feed.earlier = await this.earlierRows(conversationId, first);
      feed.firstEntryId = first;
    }

    const next = withEarlier(feed.earlier, transcriptRows(value, this.labels));
    const sent = this.fingerprints(next.rows);
    const changed = next.rows.filter((row) => feed.sent.get(row.id) !== sent.get(row.id));
    const removed = [...feed.sent.keys()].filter((id) => !sent.has(id));
    const after: Record<string, string | null> = {};

    next.rows.forEach((row, index) => {
      if (!feed.sent.has(row.id)) {
        after[row.id] = next.rows[index - 1]?.id ?? null;
      }
    });

    const statusChanged = JSON.stringify(next.status) !== JSON.stringify(feed.current.status);

    feed.current = next;
    feed.sent = sent;

    if (changed.length || removed.length || statusChanged) {
      this.send({
        conversationId,
        reset: false,
        rows: changed,
        after,
        removed,
        status: next.status,
      });
    }
  }

  private fingerprints(rows: readonly TranscriptRow[]) {
    return new Map(rows.map((row) => [row.id, JSON.stringify(row)]));
  }

  private reset(conversationId: string, { rows, status }: Projection): TranscriptUpdate {
    return { conversationId, reset: true, rows, after: {}, removed: [], status };
  }
}
