// The differential test of the two indexers (#1225): each scenario of services/crates/indexer/tests/differential/ is a
// scripted chain (blocks mined, reorganised, the last L1-accepted block moved, the indexer settled in between), replayed
// here through this indexer and its fake node; the status (and the reason of a halt), the served block and the dump of
// every table must equal the scenario's `.dump.json`. The Rust indexer replays the same scenarios through its own fake
// node and compares the same file (services/crates/indexer/tests/differential.rs), so both databases are equal table for
// table.
//
// `PAVED_WRITE_DIFFERENTIAL=1 bun run test --filter @paved/indexer -- differential` writes the dumps instead: a new
// scenario, or a change of this indexer that the Rust one follows in the same pull request.
import { existsSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { describe, expect, test } from "vitest";
import { ev, type FakeEvent } from "./testing/fake-node.ts";
import { replay, type Scenario } from "./testing/scenario.ts";
import { DecodeError, decode } from "./events.ts";

const DIR = fileURLToPath(new URL("../../../services/crates/indexer/tests/differential/", import.meta.url));
const WRITE = process.env.PAVED_WRITE_DIFFERENTIAL === "1";
const VECTORS = `${DIR}vectors/decode.json`;

const scenarios = readdirSync(DIR)
  .filter((file) => file.endsWith(".json") && !file.endsWith(".dump.json"))
  .sort();

describe("the differential scenarios (#1225)", () => {
  test("there are scenarios", () => {
    expect(scenarios.length).toBeGreaterThan(0);
  });

  for (const file of scenarios) {
    test(file, async () => {
      const scenario = JSON.parse(readFileSync(`${DIR}${file}`, "utf8")) as Scenario;
      const { indexer } = await replay(scenario);
      const outcome = {
        status: indexer.status,
        reason: indexer.reason,
        served: indexer.served?.number ?? null,
        tables: indexer.store.dump(),
      };
      const dumpFile = `${DIR}${file.replace(/\.json$/, ".dump.json")}`;
      if (WRITE) writeFileSync(dumpFile, `${JSON.stringify(outcome, null, 1)}\n`);
      expect(outcome).toEqual(JSON.parse(readFileSync(dumpFile, "utf8")));
    });
  }
});

// The scenarios recorded from the TypeScript tests (testing/record.ts, `PAVED_RECORD_SCENARIOS=1`): a file per test file,
// one scenario per line; its dump holds the outcome of each, one per line.
const RECORDED = `${DIR}recorded/`;
const recorded = existsSync(RECORDED)
  ? readdirSync(RECORDED)
      .filter((file) => file.endsWith(".json") && !file.endsWith(".dump.json"))
      .sort()
  : [];

describe("the scenarios recorded from the tests (#1225)", () => {
  test("there are recorded scenarios", () => {
    expect(recorded.length).toBeGreaterThan(0);
  });

  for (const file of recorded) {
    // catchup.json: past 5 s on the runner's client job (timed out at 5.6 and 5.9 s), 6.3 s whole on a loaded VPS: 3x, rounded.
    test(file, async () => {
      const scenarios = JSON.parse(readFileSync(`${RECORDED}${file}`, "utf8")) as Scenario[];
      const outcomes = [];
      for (const scenario of scenarios) {
        const { indexer, late } = await replay(scenario);
        // Every change a test made while the indexer read is made while this one reads.
        expect(late, scenario.tests?.[0]).toBe(0);
        outcomes.push({
          status: indexer.status,
          reason: indexer.reason,
          served: indexer.served?.number ?? null,
          rewinds: indexer.rewindCount,
          tables: indexer.store.dump(),
        });
      }
      const dumpFile = `${RECORDED}${file.replace(/\.json$/, ".dump.json")}`;
      if (WRITE) writeFileSync(dumpFile, `[\n${outcomes.map((o) => JSON.stringify(o)).join(",\n")}\n]\n`);
      expect(outcomes).toEqual(JSON.parse(readFileSync(dumpFile, "utf8")));
    }, 20_000);
  }
});

// The payload check (services/crates/indexer/src/decode.rs, tests/decode.rs): one event of each indexed name as the fake
// node's builders write it (a few names for Renamed's rules), and from each the vectors `mutations` derives: one member
// short or long, and each felt replaced by each of VALUES (small values for the fields' ranges, then a u64's and a u128's
// width). The fixture holds the samples, the values and this decoder's verdict of each vector in order, one letter: i
// indexed, s skipped, r refused. The Rust indexer derives the same vectors and must give the same verdicts.
const A = 0xa1n;
const SAMPLES: FakeEvent[] = [
  ev.spawned("challenge", 1, A),
  ev.over("challenge", 1, A, 50),
  ev.economySet(),
  ev.collectionSet(),
  ev.questDefined(3, { tasks: [[1, 5], [2, 7]], conditions: [4] }),
  ev.questProgressed(A, 1, 2),
  ev.questRetired(3),
  ev.achievementDefined(4, { tasks: [[3, 1]] }),
  ev.achievementProgressed(A, 3, 1),
  ev.achievementRetired(4),
  ev.questCobblesSet(3, 5),
  ev.achievementCobblesSet(4, 2),
  ev.cobblesClaimed(A, 1, 3, 20, 5, 5),
  ev.creditClaimed(A, 1, 20, 1),
  ev.creditSpent(A, 2, 0),
  ev.packSet(1, 100, 5_000_000n),
  ev.packBought(A, 1, 100, 5_000_000n, 0, 105),
  ev.skinPriced(2, 3, 60),
  ev.skinBought(A, 2, 3, 60, 45),
  ev.skinsActivated(A, 0x0302n),
  ev.cobblesSpent(A, 0x8888, 0x534b494en, 9, 87),
  ev.xpGained(A, 1, 10, 30, 1),
  ev.sold(A),
  ev.purchased(5, A),
  ev.recorded(5, 4000, true),
  ev.dayClosed(100),
  ev.settled(5, A),
  ev.minted(A, 7),
  ev.minted(A, 2n ** 32n + 5n),
  ev.attackOpened(A, 0xb2, 1),
  ev.attackFinished(A, 0xb2, 1, { score: 30, stars: 2, gained: 5, lost: 1 }),
  ev.attackSkipped(A, 0xb2, 2),
  ev.vaultClaimed(A, 10n ** 6n),
  ev.vaultCollected(A, 0xb2, 10n ** 6n),
  ev.renamed(A, "ada", 5, 1),
  ev.renamed(A, "Ada Lovelace-II", 5, 2),
  ev.renamed(A, "Δέλτα", 5, 1),
  ev.renamed(A, "Ада", 5, 1),
  ev.renamed(A, "ab", 5, 1),
  ev.renamed(A, "adaΔ", 5, 1),
  ev.renamed(A, "ada  b", 5, 1),
  ev.renamed(A, "ada😀", 5, 1),
  ev.renamed(A, "a".repeat(31), 5, 1),
  ev.built("challenge", 1),
];
const VALUES = [0n, 2n, 3n, 9n, 101n, 1n << 64n, 1n << 128n].map((v) => `0x${v.toString(16)}`);

function verdict(event: FakeEvent): "i" | "s" | "r" {
  try {
    return decode(event.source, event.keys, event.data) === null ? "s" : "i";
  } catch (error) {
    if (error instanceof DecodeError) return "r";
    throw error;
  }
}

/** The vectors of a sample, in order (tests/decode.rs's `mutations` is the same). */
function mutations(event: FakeEvent): FakeEvent[] {
  const out: FakeEvent[] = [event];
  if (event.data.length > 0) out.push({ ...event, data: event.data.slice(0, -1) });
  if (event.keys.length > 1) out.push({ ...event, keys: event.keys.slice(0, -1) });
  out.push({ ...event, data: [...event.data, "0x0"] }, { ...event, keys: [...event.keys, "0x0"] });
  for (const value of VALUES) {
    for (let i = 1; i < event.keys.length; i++) out.push({ ...event, keys: event.keys.map((k, j) => (j === i ? value : k)) });
    for (let i = 0; i < event.data.length; i++) out.push({ ...event, data: event.data.map((d, j) => (j === i ? value : d)) });
  }
  return out;
}

describe("the payload check's vectors (#1225)", () => {
  test("each vector keeps this decoder's verdict", () => {
    const fixture = {
      samples: SAMPLES.map(({ source, keys, data }) => ({ source, keys, data })),
      values: VALUES,
      verdicts: SAMPLES.flatMap(mutations).map(verdict).join(""),
    };
    if (WRITE) writeFileSync(VECTORS, `${JSON.stringify(fixture)}\n`);
    expect(fixture).toEqual(JSON.parse(readFileSync(VECTORS, "utf8")));
  });
});
