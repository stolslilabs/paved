import { describe, expect, test } from "vitest";
import { EventIndexer } from "../src/event-indexer";
import { IndexerError, type IndexerClient } from "../src/indexer";

// The Rust indexer's routes of the Masterpiece and the Colossus (#1329) as `EventIndexer` reads them: each path and its parameters,
// the answer's data passed as is, and a bad id refused before anything is asked.

/** A reader that keeps each path and its parameters and answers `{ data: { path } }`. */
function reader() {
  const asked: { path: string; params: Record<string, string | number | undefined> }[] = [];
  const wire: IndexerClient["wire"] = async (path, params = {}) => {
    asked.push({ path, params });
    return { data: { path } } as never;
  };
  return { asked, indexer: new EventIndexer({ wire }) };
}

describe("the Masterpiece's and the Colossus's routes", () => {
  test("build their paths and parameters", async () => {
    const { asked, indexer } = reader();
    await indexer.masterpieceWeek(3000, "0xA11CE");
    await indexer.masterpieceRanking(3000, { limit: 10, offset: 20, viewer: "0xa11ce" });
    await indexer.masterpieceBoard(3000, "0xa11ce");
    await indexer.colossusWeek(3000, null);
    await indexer.colossusBuilders(3000, { limit: 100 });
    const board = await indexer.colossusBoard(3000, 4);
    expect(board).toEqual({ path: "/v1/colossus/weeks/3000/boards/4" });
    expect(asked.map((a) => a.path)).toEqual([
      "/v1/masterpiece/weeks/3000",
      "/v1/masterpiece/weeks/3000/ranking",
      `/v1/masterpiece/weeks/3000/players/${asked[2]!.path.split("/").pop()}`,
      "/v1/colossus/weeks/3000",
      "/v1/colossus/weeks/3000/builders",
      "/v1/colossus/weeks/3000/boards/4",
    ]);
    expect(BigInt(asked[2]!.path.split("/").pop()!)).toBe(0xa11cen);
    expect(BigInt(asked[0]!.params.viewer as string)).toBe(0xa11cen);
    expect(asked[1]!.params).toMatchObject({ limit: 10, offset: 20 });
    expect(asked[3]!.params.viewer).toBeUndefined();
    expect(asked[4]!.params).toMatchObject({ limit: 100, offset: undefined, viewer: undefined });
  });

  test("refuse a week or a board that is not an id", () => {
    const { indexer } = reader();
    expect(() => indexer.masterpieceWeek(-1)).toThrow(IndexerError);
    expect(() => indexer.colossusBoard(3000, 1.5)).toThrow(IndexerError);
  });
});
