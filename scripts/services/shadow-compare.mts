/**
 * The shadow run's comparison (#1227, I5): the TypeScript indexer and the Rust one (`paved-services --role indexer`) follow the
 * same network; once an hour this asks both the same requests and reports every difference.
 *
 *   node scripts/services/shadow-compare.mts --ts http://127.0.0.1:8787 --rust http://127.0.0.1:8789 \
 *     [--origin https://paved.bal7hazar.com] [--players 8] [--report <file.jsonl>]
 *
 * What is compared, request by request: the status, the headers a client reads (content-type, cache-control, vary,
 * access-control-allow-origin, retry-after) and the body's bytes. The one field left out is the envelope's `behind`, each
 * process's own distance to the tip it last saw. Two answers can only be compared at the same served block, so a pair served
 * at two different heights (one indexer has moved on) is asked again, up to `ATTEMPTS` times; a pair that never meets is a
 * difference ("served blocks did not meet"), and is listed in `moved` too. Anything else is compared as it is: the same height
 * with another hash, a 503 or a 500 on one side only, an answer with no head, are differences at once.
 *
 * The requests: `/v1/head`, the lists (tournaments, definitions, packs, skins), the two latest days' leaderboards, and the
 * player routes of #1226's golden list for a sample of live players (the latest days' leaderboards, read from the TypeScript
 * indexer, the reference), with one of each player's games and a name.
 *
 * Its output: one line per difference on stdout, then a summary line; with `--report`, the run as one JSON line appended to the
 * file (the differences, the counts and each side's latency at the 50th and 99th percentile). Exit 0 when nothing differs, 1
 * when something does (a request one side did not answer included), 2 on a usage error or when the TypeScript indexer cannot be
 * sampled.
 */
import { appendFileSync } from "node:fs";
import { parseArgs } from "node:util";

/** One HTTP answer, as compared. */
export type Seen = { status: number; headers: Record<string, string>; body: string; ms: number };
export type Difference = { target: string; what: string; ts: string; rust: string };
export type Get = (base: string, target: string) => Promise<Seen>;

/** The headers a client reads. */
export const HEADERS = ["content-type", "cache-control", "vary", "access-control-allow-origin", "retry-after"] as const;
export const ATTEMPTS = 6;

/** The height of an answer's served block, or undefined when its body has no `head` object (an error page, a 503 with none). */
export function heightOf(body: string): number | undefined {
  try {
    const head = (JSON.parse(body) as { head?: { number?: unknown } | null }).head;
    return typeof head?.number === "number" ? head.number : undefined;
  } catch {
    return undefined;
  }
}

/** The body without the envelope's `behind` (it follows `head`, whose object holds no nested object). */
export function withoutBehind(body: string): string {
  return body.replace(/^(\{"version":\d+,"status":"[a-z]+","head":(?:null|\{[^{}]*\})),"behind":\d+/, "$1");
}

/**
 * How two answers differ: null when they do not, "moved" when both are served at a block and at two different heights (to be
 * asked again). Everything else is compared, the head included (in the body's bytes).
 */
export function compare(target: string, ts: Seen, rust: Seen): Difference | "moved" | null {
  const [a, b] = [heightOf(ts.body), heightOf(rust.body)];
  if (a !== undefined && b !== undefined && a !== b) return "moved";
  if (ts.status !== rust.status) return { target, what: "status", ts: String(ts.status), rust: String(rust.status) };
  for (const name of HEADERS) {
    if ((ts.headers[name] ?? "") !== (rust.headers[name] ?? "")) {
      return { target, what: `header ${name}`, ts: ts.headers[name] ?? "(none)", rust: rust.headers[name] ?? "(none)" };
    }
  }
  const x = withoutBehind(ts.body);
  const y = withoutBehind(rust.body);
  if (x === y) return null;
  let at = 0;
  while (at < x.length && x[at] === y[at]) at++;
  const around = (s: string) => s.slice(Math.max(0, at - 60), at + 60);
  return { target, what: `body, from character ${at}`, ts: around(x), rust: around(y) };
}

/** The routes asked whatever the sample (the lists). */
export const FIXED = ["/v1/head", "/v1/tournaments", "/v1/tournaments?limit=5", "/v1/definitions", "/v1/packs", "/v1/skins", "/v1/skins?theme=1"];

/** The player routes of #1226's golden list (`tests/differential/api/players.json`); `{p}` is the player, `{d}` a day. */
export const PLAYER = [
  "/v1/players/{p}",
  "/v1/players/{p}/games",
  "/v1/players/{p}/games?limit=1",
  "/v1/players/{p}/games?contract=challenge",
  "/v1/players/{p}/quests",
  "/v1/players/{p}/quests?day={d}",
  "/v1/players/{p}/achievements",
  "/v1/players/{p}/claims",
  "/v1/players/{p}/claims?day={d}",
  "/v1/players/{p}/cobbles",
  "/v1/players/{p}/skins",
  "/v1/players/{p}/packs",
  "/v1/players/{p}/packs?limit=1",
  "/v1/players/{p}/referrals",
  "/v1/players/{p}/vault/claims",
  "/v1/players/{p}/attacks",
  "/v1/players/{p}/defences",
  "/v1/players/{p}/tournaments/{d}",
];

/** What the sample found on the reference: the latest days, players with a day each, one game each, names. */
export type Sample = { days: number[]; players: { id: string; day: number }[]; games: string[]; names: string[] };

/** Every target of a run. */
export function targets(sample: Sample): string[] {
  const out = [...FIXED];
  for (const day of sample.days) out.push(`/v1/tournaments/${day}`, `/v1/tournaments/${day}/leaderboard`, `/v1/tournaments/${day}/leaderboard?limit=10&offset=1`);
  for (const { id, day } of sample.players) for (const t of PLAYER) out.push(t.replaceAll("{p}", id).replaceAll("{d}", String(day)));
  for (const game of sample.games) out.push(`/v1/games/${game}`);
  for (const name of sample.names) out.push(`/v1/names/${encodeURIComponent(name)}`);
  return [...new Set(out)];
}

/** The sample, read from the reference (the TypeScript indexer): the two latest days and up to `count` of their players. */
export async function sampleOf(get: Get, base: string, count: number): Promise<Sample> {
  const json = async (target: string) => {
    const seen = await get(base, target);
    if (seen.status !== 200) throw new Error(`${target}: HTTP ${seen.status} ${seen.body.slice(0, 200)}`);
    return JSON.parse(seen.body);
  };
  const days: number[] = (await json("/v1/tournaments?limit=2")).tournaments.map((t: { id: number }) => t.id);
  const sample: Sample = { days, players: [], games: [], names: [] };
  for (const day of days) {
    const board = await json(`/v1/tournaments/${day}/leaderboard?limit=${Math.max(1, count)}`);
    for (const entry of board.entries as { player_id: string; name?: string | null }[]) {
      if (sample.players.length >= count || sample.players.some((p) => p.id === entry.player_id)) continue;
      sample.players.push({ id: entry.player_id, day });
      if (entry.name) sample.names.push(entry.name);
    }
  }
  for (const { id } of sample.players) {
    const game = (await json(`/v1/players/${id}/games?limit=1`)).games[0] as { contract: string; game_id: number } | undefined;
    if (game) sample.games.push(`${game.contract}/${game.game_id}`);
  }
  return sample;
}

/** One GET with the client's Origin (fetch), timed. */
export const getWith =
  (origin: string): Get =>
  async (base, target) => {
    const started = performance.now();
    const response = await fetch(base + target, { headers: { origin }, signal: AbortSignal.timeout(15_000) });
    const body = await response.text();
    const headers: Record<string, string> = {};
    for (const name of HEADERS) {
      const value = response.headers.get(name);
      if (value !== null) headers[name] = value;
    }
    return { status: response.status, headers, body, ms: performance.now() - started };
  };

const sleep = (ms: number) => new Promise((done) => setTimeout(done, ms));

/** The `q` quantile (0 to 1) of `values`, nearest rank; 0 for none. */
export function quantile(values: number[], q: number): number {
  if (values.length === 0) return 0;
  const sorted = [...values].sort((x, y) => x - y);
  return sorted[Math.min(sorted.length - 1, Math.max(0, Math.ceil(q * sorted.length) - 1))]!;
}

export type Run = {
  at: string;
  sample: Sample;
  asked: number;
  same: number;
  moved: string[];
  differences: Difference[];
  latency: { ts: { p50: number; p99: number }; rust: { p50: number; p99: number } };
};

/** Asks both indexers every target, each pair at the same served block when it can. */
export async function run(get: Get, ts: string, rust: string, sample: Sample, pause = 5_000): Promise<Run> {
  const result: Run = { at: new Date().toISOString(), sample, asked: 0, same: 0, moved: [], differences: [], latency: { ts: { p50: 0, p99: 0 }, rust: { p50: 0, p99: 0 } } };
  const times = { ts: [] as number[], rust: [] as number[] };
  for (const target of targets(sample)) {
    result.asked++;
    let outcome: Difference | "moved" | null = "moved";
    let last: [Seen, Seen] | undefined;
    let limited = 0;
    for (let attempt = 0; attempt < ATTEMPTS && outcome === "moved"; attempt++) {
      if (attempt > 0) await sleep(pause);
      const [x, y] = await Promise.allSettled([get(ts, target), get(rust, target)]);
      if (x.status === "rejected" || y.status === "rejected") {
        // No answer from one side (refused, reset, timed out): a difference of this pair; the run goes on, so the differences
        // already found and the report are kept.
        const said = (r: PromiseSettledResult<Seen>) => (r.status === "fulfilled" ? `HTTP ${r.value.status}` : `no answer: ${String((r.reason as Error)?.message ?? r.reason)}`);
        outcome = { target, what: "no answer", ts: said(x), rust: said(y) };
        break;
      }
      const [a, b] = [x.value, y.value];
      if ((a.status === 429 || b.status === 429) && limited++ < 10) {
        // A rate limit on one side only says how fast this script asks: wait, ask again.
        await sleep(1_000 * Math.max(Number(a.headers["retry-after"] ?? 0), Number(b.headers["retry-after"] ?? 0), 1));
        attempt--;
        continue;
      }
      times.ts.push(a.ms);
      times.rust.push(b.ms);
      outcome = compare(target, a, b);
      last = [a, b];
    }
    if (outcome === null) result.same++;
    else if (outcome !== "moved") result.differences.push(outcome);
    else {
      // Never at the same height: one indexer lags or is stuck. That is what the shadow run is there to see.
      result.moved.push(target);
      const height = (seen?: Seen) => String(seen ? heightOf(seen.body) : "none");
      result.differences.push({ target, what: `served blocks did not meet in ${ATTEMPTS} attempts`, ts: height(last?.[0]), rust: height(last?.[1]) });
    }
  }
  for (const side of ["ts", "rust"] as const) {
    result.latency[side] = { p50: Math.round(quantile(times[side], 0.5) * 10) / 10, p99: Math.round(quantile(times[side], 0.99) * 10) / 10 };
  }
  return result;
}

async function main(): Promise<number> {
  const { values } = parseArgs({
    options: { ts: { type: "string" }, rust: { type: "string" }, origin: { type: "string", default: "https://paved.bal7hazar.com" }, players: { type: "string", default: "8" }, report: { type: "string" } },
  });
  const count = Number(values.players);
  if (!values.ts || !values.rust || !Number.isInteger(count) || count < 0) {
    console.error("usage: shadow-compare.mts --ts <url> --rust <url> [--origin <origin>] [--players <n>] [--report <file.jsonl>]");
    return 2;
  }
  const get = getWith(values.origin!);
  let sample: Sample;
  try {
    sample = await sampleOf(get, values.ts, count);
  } catch (error) {
    console.error(`shadow-compare: cannot sample the TypeScript indexer: ${(error as Error).message}`);
    return 2;
  }
  let result: Run;
  try {
    result = await run(get, values.ts, values.rust, sample);
  } catch (error) {
    console.error(`shadow-compare: the run failed: ${(error as Error).message}`);
    return 2;
  }
  for (const d of result.differences) console.log(`DIFFERENT ${d.target}: ${d.what}\n  ts:   ${d.ts}\n  rust: ${d.rust}`);
  if (values.report) appendFileSync(values.report, JSON.stringify(result) + "\n");
  const { ts, rust } = result.latency;
  console.log(
    `${result.differences.length === 0 ? "same" : "DIFFERENT"}: ${result.asked} asked, ${result.same} same, ${result.differences.length} different, ${result.moved.length} moved; ` +
      `${result.sample.players.length} players, days ${result.sample.days.join(", ") || "none"}; ms p50/p99 ts ${ts.p50}/${ts.p99}, rust ${rust.p50}/${rust.p99}`,
  );
  return result.differences.length === 0 ? 0 : 1;
}

if (import.meta.main) process.exitCode = await main();
