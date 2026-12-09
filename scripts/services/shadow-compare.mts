/**
 * The shadow run's comparison (#1227): asks the TypeScript and the Rust indexer the same requests and reports every difference.
 *
 *   node scripts/services/shadow-compare.mts --ts <url> --rust <url> [--origin <origin>] [--players 8] [--report <file.jsonl>]
 *
 * Compared: the status, the headers a client reads, the body's bytes but the envelope's `behind` (each process's own). Two 200s
 * served at two heights are asked again (`ATTEMPTS`, then a difference); after one such pair the next get one attempt each, so a
 * lasting skew costs seconds, not the run. Anything else differing (a 503 or an error on one side, another hash, no answer) is a
 * difference at once. Past `budget` the targets left are one difference, and the report is still written. Requests: the lists,
 * the two latest days, #1226's golden player routes for live players (sampled from the TypeScript indexer), a game and a name each.
 * Exit 0: no difference; 1: differences; 2: usage, or the TypeScript indexer cannot be sampled.
 */
import { appendFileSync } from "node:fs";
import { parseArgs } from "node:util";

export type Seen = { status: number; headers: Record<string, string>; body: string; ms: number };
export type Difference = { target: string; what: string; ts: string; rust: string };
export type Get = (base: string, target: string) => Promise<Seen>;
export type Sample = { days: number[]; players: { id: string; day: number }[]; games: string[]; names: string[] };

export const HEADERS = ["content-type", "cache-control", "vary", "access-control-allow-origin", "retry-after"] as const;
export const ATTEMPTS = 6;

/** The height of an answer's served block, or undefined when its body has no `head` object. */
export function heightOf(body: string): number | undefined {
  const head = ((): { number?: unknown } | null | undefined => { try { return JSON.parse(body).head; } catch { return undefined; } })();
  return typeof head?.number === "number" ? head.number : undefined;
}

/** The body without the envelope's `behind` (it follows `head`, an object with no nested one). */
export const withoutBehind = (body: string) => body.replace(/^(\{"version":\d+,"status":"[a-z]+","head":(?:null|\{[^{}]*\})),"behind":\d+/, "$1");

/** null: the same; "moved": two 200s at two heights; else the first difference. */
export function compare(target: string, ts: Seen, rust: Seen): Difference | "moved" | null {
  const [a, b] = [heightOf(ts.body), heightOf(rust.body)];
  if (ts.status === 200 && rust.status === 200 && a !== undefined && b !== undefined && a !== b) return "moved";
  if (ts.status !== rust.status) return { target, what: "status", ts: String(ts.status), rust: String(rust.status) };
  for (const name of HEADERS) {
    if ((ts.headers[name] ?? "") !== (rust.headers[name] ?? "")) return { target, what: `header ${name}`, ts: ts.headers[name] ?? "(none)", rust: rust.headers[name] ?? "(none)" };
  }
  const [x, y] = [withoutBehind(ts.body), withoutBehind(rust.body)];
  if (x === y) return null;
  let at = 0;
  while (at < x.length && x[at] === y[at]) at++;
  const around = (s: string) => s.slice(Math.max(0, at - 60), at + 60);
  return { target, what: `body, from character ${at}`, ts: around(x), rust: around(y) };
}

const PLAYER = ["", "/games", "/games?limit=1", "/games?contract=challenge", "/quests", "/quests?day={d}", "/achievements", "/claims", "/claims?day={d}", "/cobbles", "/skins", "/packs", "/packs?limit=1", "/referrals", "/vault/claims", "/attacks", "/defences", "/tournaments/{d}"];

/** Every target of a run. */
export function targets(sample: Sample): string[] {
  const out = ["/v1/head", "/v1/tournaments", "/v1/tournaments?limit=5", "/v1/definitions", "/v1/packs", "/v1/skins", "/v1/skins?theme=1"];
  for (const d of sample.days) out.push(`/v1/tournaments/${d}`, `/v1/tournaments/${d}/leaderboard`, `/v1/tournaments/${d}/leaderboard?limit=10&offset=1`);
  for (const { id, day } of sample.players) for (const t of PLAYER) out.push(`/v1/players/${id}${t.replaceAll("{d}", String(day))}`);
  for (const game of sample.games) out.push(`/v1/games/${game}`);
  for (const name of sample.names) out.push(`/v1/names/${encodeURIComponent(name)}`);
  return [...new Set(out)];
}

/** The two latest days and up to `count` of their players, read from the reference (the TypeScript indexer). */
export async function sampleOf(get: Get, base: string, count: number): Promise<Sample> {
  const json = async (target: string) => {
    const seen = await get(base, target);
    return seen.status === 200 ? JSON.parse(seen.body) : Promise.reject(new Error(`${target}: HTTP ${seen.status} ${seen.body.slice(0, 200)}`));
  };
  const days: number[] = (await json("/v1/tournaments?limit=2")).tournaments.map((t: { id: number }) => t.id);
  const sample: Sample = { days, players: [], games: [], names: [] };
  for (const day of days) {
    for (const entry of (await json(`/v1/tournaments/${day}/leaderboard?limit=${Math.max(1, count)}`)).entries as { player_id: string; name?: string | null }[]) {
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

const getWith = (origin: string): Get => async (base, target) => {
  const started = performance.now();
  const response = await fetch(base + target, { headers: { origin }, signal: AbortSignal.timeout(15_000) });
  const body = await response.text();
  const headers: Record<string, string> = {};
  for (const name of HEADERS) if (response.headers.get(name) !== null) headers[name] = response.headers.get(name)!;
  return { status: response.status, headers, body, ms: performance.now() - started };
};

/** The `q` quantile of `values`, nearest rank; 0 for none. */
export function quantile(values: number[], q: number): number {
  const sorted = [...values].sort((x, y) => x - y);
  return sorted.length === 0 ? 0 : sorted[Math.min(sorted.length - 1, Math.max(0, Math.ceil(q * sorted.length) - 1))]!;
}

export type Run = { at: string; sample: Sample; asked: number; same: number; moved: string[]; differences: Difference[]; latency: Record<"ts" | "rust", { p50: number; p99: number }> };
export type Clock = { now: () => number; sleep: (ms: number) => Promise<void> };
const realClock: Clock = { now: () => Date.now(), sleep: (ms) => new Promise((done) => setTimeout(done, ms)) };

/** Asks both indexers every target, each pair at one height when it can, within `budget` ms. */
export async function run(get: Get, ts: string, rust: string, sample: Sample, pause = 5_000, budget = 15 * 60_000, clock = realClock): Promise<Run> {
  const result: Run = { at: new Date(clock.now()).toISOString(), sample, asked: 0, same: 0, moved: [], differences: [], latency: { ts: { p50: 0, p99: 0 }, rust: { p50: 0, p99: 0 } } };
  const times = { ts: [] as number[], rust: [] as number[] };
  const all = targets(sample);
  const started = clock.now();
  let skewed = false;
  for (const [i, target] of all.entries()) {
    if (clock.now() - started > budget) {
      result.differences.push({ target: all[i]!, what: `run budget of ${budget / 1000} s spent`, ts: `${all.length - i} targets not asked`, rust: "" });
      break;
    }
    result.asked++;
    let outcome: Difference | "moved" | null = "moved";
    let last: [Seen, Seen] | undefined;
    for (let attempt = 0, limited = 0; attempt < (skewed ? 1 : ATTEMPTS) && outcome === "moved"; attempt++) {
      if (attempt > 0) await clock.sleep(pause);
      const [x, y] = await Promise.allSettled([get(ts, target), get(rust, target)]);
      const said = (r: PromiseSettledResult<Seen>) => (r.status === "fulfilled" ? `HTTP ${r.value.status}` : `no answer: ${String((r.reason as Error)?.message ?? r.reason)}`);
      if (x.status === "rejected" || y.status === "rejected") {
        outcome = { target, what: "no answer", ts: said(x), rust: said(y) };
        break;
      }
      const [a, b] = [x.value, y.value];
      if ((a.status === 429 || b.status === 429) && limited++ < 10) {
        // This script's own pace: wait, ask again.
        await clock.sleep(1_000 * Math.max(Number(a.headers["retry-after"] ?? 0), Number(b.headers["retry-after"] ?? 0), 1));
        attempt--;
        continue;
      }
      times.ts.push(a.ms);
      times.rust.push(b.ms);
      outcome = compare(target, a, b);
      last = [a, b];
    }
    skewed = outcome === "moved";
    if (outcome === null) result.same++;
    else if (outcome !== "moved") result.differences.push(outcome);
    else {
      result.moved.push(target);
      const height = (seen?: Seen) => String(seen ? heightOf(seen.body) : "none");
      result.differences.push({ target, what: "served blocks did not meet", ts: height(last?.[0]), rust: height(last?.[1]) });
    }
  }
  for (const side of ["ts", "rust"] as const) result.latency[side] = { p50: Math.round(quantile(times[side], 0.5) * 10) / 10, p99: Math.round(quantile(times[side], 0.99) * 10) / 10 };
  return result;
}

async function main(): Promise<number> {
  const { values: v } = parseArgs({ options: { ts: { type: "string" }, rust: { type: "string" }, origin: { type: "string", default: "https://paved.bal7hazar.com" }, players: { type: "string", default: "8" }, report: { type: "string" } } });
  const count = Number(v.players);
  if (!v.ts || !v.rust || !Number.isInteger(count) || count < 0) return (console.error("usage: shadow-compare.mts --ts <url> --rust <url> [--origin <o>] [--players <n>] [--report <file>]"), 2);
  const get = getWith(v.origin!);
  const sample = await sampleOf(get, v.ts, count).catch((error: Error) => console.error(`shadow-compare: cannot sample the TypeScript indexer: ${error.message}`));
  if (!sample) return 2;
  const r = await run(get, v.ts, v.rust, sample);
  for (const d of r.differences) console.log(`DIFFERENT ${d.target}: ${d.what}\n  ts:   ${d.ts}\n  rust: ${d.rust}`);
  if (v.report) appendFileSync(v.report, JSON.stringify(r) + "\n");
  const verdict = r.differences.length === 0 ? "same" : "DIFFERENT";
  console.log(`${verdict}: ${r.asked} asked, ${r.same} same, ${r.differences.length} different, ${r.moved.length} moved; ${sample.players.length} players; ms p50/p99 ts ${r.latency.ts.p50}/${r.latency.ts.p99}, rust ${r.latency.rust.p50}/${r.latency.rust.p99}`);
  return r.differences.length === 0 ? 0 : 1;
}

if (import.meta.main) process.exitCode = await main();
