// The social rules' parity fixture (#1231): `services/fixtures/social-rules.json`. `config` is the figures the social
// service enforces and serves in `GET /v1/config`, from game-core's constants. `cases` is each figure as game-core's refusal
// functions draw it: the generator searches the value where a function starts or stops refusing (it never reads the
// constant), and records that bound with the refusal's code. The service's tests compare its `/v1/config` with `config`,
// each case's bound with the served figure, and each code with `protocol`'s `ErrorCode`; so a refusal function changed
// without its constant changes the file, and fails the service's replay. `__tests__/social-rules.test.ts` fails while the
// file is out of date. Run `bun run generate:social-rules` in `packages/game-core`.

import { writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  CHAT_INTERVAL_S,
  CHAT_MESSAGE_MAX,
  CHAT_PAGE_SIZE,
  CHAT_RETENTION_S,
  CHAT_WORLD_INTERVAL_S,
  CHAT_WORLD_MIN_LEVEL,
  CHAT_WORLD_PER_MINUTE,
  FOLLOW_LIMIT,
  GUILD_ANNOUNCEMENT_MAX,
  GUILD_DESCRIPTION_MAX,
  GUILD_INVITE_TTL_S,
  GUILD_KICK_COOLDOWN_S,
  GUILD_KICK_REASON_MAX,
  GUILD_MAX_MEMBERS,
  GUILD_NAME_MAX,
  GUILD_NAME_MIN,
  GUILD_REQUEST_MESSAGE_MAX,
  GUILD_RIGHTS,
  ONLINE_WINDOW_S,
  acceptInvitationRefusal,
  blockPlayer,
  checkFollow,
  followPlayer,
  removeFollower,
  unblockPlayer,
  unfollowPlayer,
  filterWords,
  normalMessage,
  declineRequestRefusal,
  editSettingsRefusal,
  guildNameRefusal,
  guildSettingsInvalid,
  inviteRefusal,
  joinRefusal,
  kickRefusal,
  messageTextRefusal,
  postAnnouncementRefusal,
  promoteRefusal,
  announcementTextRefusal,
  rateRefusal,
  requestRefusal,
  sendRefusal,
  searchPlayers,
  type FollowGraph,
  type GraphWrite,
  type GuildRank,
  type SentMessage,
  type GuildSettings,
} from "../src/social";

const HERE = dirname(fileURLToPath(import.meta.url));
export const SOCIAL_RULES_TARGET = resolve(HERE, "../../../services/fixtures/social-rules.json");
export const TEXT_TABLES_TARGET = resolve(HERE, "../../../services/crates/protocol/src/text_tables.rs");

/**
 * `max`: the largest value allowed (the next refused); `min`: the smallest allowed (the one before refused); `first`: the
 * smallest value refused (a count reached, a time elapsed).
 */
type Kind = "max" | "min" | "first";

interface Case {
  /** The `/v1/config` field the bound is, `guild_rights.invite` for a nested one. */
  figure: string;
  function: string;
  kind: Kind;
  bound: number;
  code: string;
}

const HIGH = 2_000_000;

/** The bound of a refusal `at(n)` (null: allowed) that refuses on one side of it with `code`, searched over 0..HIGH. */
function search(figure: string, fn: string, kind: Kind, code: string, at: (n: number) => string | null, high = HIGH): Case {
  const refused = (n: number) => at(n) !== null;
  // `max` and `first` refuse above the bound, `min` below it: find the first n on the refused (or allowed) side.
  const flipsAt = (pred: (n: number) => boolean) => {
    let [lo, hi] = [0, high];
    if (!pred(hi)) throw new Error(`${figure}: ${fn} never changes over 0..${high}`);
    while (lo < hi) {
      const mid = Math.floor((lo + hi) / 2);
      if (pred(mid)) hi = mid;
      else lo = mid + 1;
    }
    return lo;
  };
  const bound = kind === "min" ? flipsAt((n) => !refused(n)) : flipsAt(refused) - (kind === "max" ? 1 : 0);
  const [allowed, refusedAt] = kind === "max" ? [bound, bound + 1] : kind === "min" ? [bound, bound - 1] : [bound - 1, bound];
  if (at(allowed) !== null || at(refusedAt) !== code) {
    throw new Error(`${figure}: ${fn} gives ${at(allowed)} at ${allowed} and ${at(refusedAt)} at ${refusedAt}, not null and ${code}`);
  }
  return { figure, function: fn, kind, bound, code };
}

const text = (n: number) => "a".repeat(n);
const settings = (description: string): GuildSettings => ({
  emblem: { icon: 0, primary: 0, secondary: 1 },
  description,
  joinType: "open",
  requirements: { level: 0, crowns: 0 },
});
const rank = (n: number) => Math.min(n, 4) as GuildRank;
const guild = { id: 1, joinType: "open" as const, requirements: { level: 0, crowns: 0 }, members: 1 };
const loner = { level: 99, crowns: 0, guild: null, pending: null };
const follows = (n: number) => ({
  follows: Array.from({ length: n }, (_, i) => ({ follower: "0x1", followed: `0x${(i + 16).toString(16)}`, at: 0 })),
  blocks: [],
});

/** Each figure a refusal function draws, with its code. */
function cases(): Case[] {
  const r = (n: number) => rank(n);
  return [
    search("chat_message_max", "messageTextRefusal", "max", "too-long", (n) => messageTextRefusal(text(Math.max(n, 1)))),
    search("chat_world_min_level", "sendRefusal", "min", "level-low", (n) => sendRefusal({ kind: "world" }, { level: n, guild: null }, "hi", [], 0), 100),
    search("chat_world_interval_s", "rateRefusal", "min", "too-fast", (n) => rateRefusal("world", [{ at: 0, text: "a" }], "b", n), 100),
    search("chat_interval_s", "rateRefusal", "min", "too-fast", (n) => rateRefusal("guild", [{ at: 0, text: "a" }], "b", n), 100),
    search("chat_world_per_minute", "rateRefusal", "first", "per-minute", (n) => rateRefusal("world", Array.from({ length: n }, (_, i) => ({ at: 0, text: `${i}` })), "b", 59), 100),
    search("follow_limit", "checkFollow", "first", "limit", (n) => {
      const check = checkFollow(follows(n), "0x1", "0xfffff");
      return check.ok ? null : check.reason;
    }, 10_000),
    search("guild_max_members", "joinRefusal", "first", "full", (n) => joinRefusal(loner, { ...guild, members: n }), 10_000),
    search("guild_name_min", "guildNameRefusal", "min", "name-length", (n) => guildNameRefusal(text(n)), 10),
    search("guild_name_max", "guildNameRefusal", "max", "name-length", (n) => (n < 3 ? null : guildNameRefusal(text(n))), 100),
    search("guild_description_max", "guildSettingsInvalid", "max", "description-length", (n) => guildSettingsInvalid(settings(text(n)))),
    search("guild_announcement_max", "announcementTextRefusal", "max", "announcement-length", (n) => announcementTextRefusal(text(Math.max(n, 1)))),
    search("guild_request_message_max", "requestRefusal", "max", "message-length", (n) => requestRefusal(loner, { ...guild, joinType: "request" }, text(n))),
    search("guild_kick_reason_max", "kickRefusal", "max", "reason-length", (n) => kickRefusal({ address: "0xa", rank: 4, lastKick: null }, { address: "0xb", rank: 0 }, 0, text(n))),
    search("guild_kick_cooldown_s", "kickRefusal", "min", "kick-cooldown", (n) => kickRefusal({ address: "0xa", rank: 3, lastKick: 0 }, { address: "0xb", rank: 0 }, n)),
    search("guild_invite_ttl_s", "acceptInvitationRefusal", "first", "invite-expired", (n) => acceptInvitationRefusal({ sentAt: 0 }, n, guild, { guild: null, rank: null, members: 0 }, false)),
    search("guild_rights.invite", "inviteRefusal", "min", "rank", (n) => inviteRefusal(r(n), guild, { guild: null, blockedInviter: false, invited: false }), 4),
    search("guild_rights.answer", "declineRequestRefusal", "min", "rank", (n) => declineRequestRefusal(r(n)), 4),
    search("guild_rights.post", "postAnnouncementRefusal", "min", "rank", (n) => postAnnouncementRefusal(r(n), "hi"), 4),
    search("guild_rights.kick", "kickRefusal", "min", "rank", (n) => kickRefusal({ address: "0xa", rank: r(n), lastKick: null }, { address: "0xb", rank: 0 }, 0), 4),
    search("guild_rights.promote", "promoteRefusal", "min", "rank", (n) => promoteRefusal({ address: "0xa", rank: r(n) }, { address: "0xb", rank: 0 }), 4),
    search("guild_rights.settings", "editSettingsRefusal", "min", "rank", (n) => editSettingsRefusal(r(n), settings("")), 4),
  ];
}

/** The World's words, texts and sends as game-core answers them (#1233): the service's `send` replays each. */
function world() {
  const words = ["ass", "darn it", "Éclair", "spam", "σ", "kit", "ΐ", "ﬆ"];
  const texts = ["  hi \t there\n ", "a\u200bb\u202ec\u0007d", "\ufeffx\u00a0y\u0085", "", " \n ", "class ASS ass. darn  it", "éclairs ÉCLAIR spam1 _spam_ x-spam", "ass·ass assass 🙂ass", "ſpam ς Σ σ ϲ", "kit KIT kıt Kit", "ΐ ΐ ﬅ", "काspam spamा ⓐspam ⅷspam"];
  const long = "é".repeat(200);
  const at = (...times: number[]): SentMessage[] => times.map((t, i) => ({ at: t, text: `m${i}` }));
  const send: { level: number; sent: SentMessage[]; text: string; now: number }[] = [
    { level: 2, sent: [], text: "hello", now: 100 },
    { level: 1, sent: [], text: "hello", now: 100 },
    { level: 0, sent: [], text: "   ", now: 100 },
    { level: 2, sent: [], text: long, now: 100 },
    { level: 2, sent: [], text: `${long}é`, now: 100 },
    { level: 1, sent: [], text: `${long}é`, now: 100 },
    { level: 2, sent: at(96), text: "b", now: 100 },
    { level: 2, sent: at(95), text: "b", now: 100 },
    { level: 2, sent: at(95), text: " M0 ", now: 100 },
    { level: 2, sent: [{ at: 0, text: "Same  Text" }], text: "same text", now: 10_000 },
    { level: 2, sent: at(41, 45, 50, 55, 60, 65, 70, 75, 80, 85), text: "b", now: 100 },
    { level: 2, sent: at(40, 45, 50, 55, 60, 65, 70, 75, 80, 85), text: "b", now: 100 },
    { level: 2, sent: at(85, 80, 75, 70, 65, 60, 55, 50, 45, 41), text: "m0", now: 100 },
    { level: 1, sent: at(99), text: "b", now: 100 },
  ];
  return {
    words,
    normal: texts.map((text) => ({ text, normal: normalMessage(text) })),
    filter: texts.map((text) => ({ text, filtered: filterWords(text, words) })),
    send: send.map((c) => ({ ...c, refusal: sendRefusal({ kind: "world" }, { level: c.level, guild: null }, c.text, c.sent, c.now) })),
  };
}

/** A graph as the fixture holds it: its follows and blocks as pairs, and `filler` follows of `0xa` to `0x1000` on. */
type Graph = { follows: [string, string][]; blocks: [string, string][]; filler: number };

const graphOf = ({ follows, blocks, filler }: Graph): FollowGraph => ({
  follows: [...Array.from({ length: filler }, (_, i) => ["0xa", `0x${(0x1000 + i).toString(16)}`]), ...follows].map(([follower, followed]) => ({ follower, followed, at: 1 })),
  blocks: blocks.map(([blocker, blocked]) => ({ blocker, blocked, at: 1 })),
});

/**
 * `follow.ts`'s writes as game-core answers them (#1232): each write of `0xa` on each graph and target (`0x0A` is `0xa` in
 * another form), with its refusal (null: allowed) and whether it changed the graph, and the follows and blocks after it but
 * the filler. The service's store replays each on the same graph.
 */
function follow() {
  const empty: Graph = { follows: [], blocks: [], filler: 0 };
  const graphs: Record<string, Graph> = {
    empty,
    following: { ...empty, follows: [["0xa", "0xb"]] },
    followed: { ...empty, follows: [["0xb", "0xa"]] },
    friends: { ...empty, follows: [["0xa", "0xb"], ["0xb", "0xa"], ["0xc", "0xa"]] },
    blocking: { ...empty, blocks: [["0xa", "0xb"]] },
    blocked: { ...empty, blocks: [["0xb", "0xa"]] },
    full: { ...empty, filler: FOLLOW_LIMIT },
    "full-following": { ...empty, follows: [["0xa", "0xb"]], filler: FOLLOW_LIMIT - 1 },
  };
  const writes: Record<string, (g: FollowGraph, target: string) => GraphWrite<string>> = {
    follow: (g, t) => followPlayer(g, "0xa", t, 2),
    unfollow: (g, t) => unfollowPlayer(g, "0xa", t),
    "remove-follower": (g, t) => removeFollower(g, "0xa", t),
    block: (g, t) => blockPlayer(g, "0xa", t, 2),
    unblock: (g, t) => unblockPlayer(g, "0xa", t),
  };
  // Each graph is built once (the writes return a new graph, never change theirs), and its filler left out by identity.
  const cases = Object.entries(graphs).flatMap(([graph, pairs]) => {
    const before = graphOf(pairs);
    const filler = new Set(before.follows.slice(0, pairs.filler));
    return Object.entries(writes).flatMap(([write, run]) =>
      ["0xb", "0xc", "0xa", "0x0A"].map((target) => {
        const answer = run(before, target);
        const after = answer.ok ? answer.graph : before;
        const kept = after.follows.filter((f) => !filler.has(f)).map((f) => [f.follower, f.followed]);
        const blocks = after.blocks.map((b) => [b.blocker, b.blocked]);
        return { graph, write, target, refusal: answer.ok ? null : answer.reason, changed: answer.ok && answer.changed, follows: kept, blocks };
      }),
    );
  });
  return { graphs, cases };
}

/**
 * `search.ts`'s answers (#1232): each query over a list of players, given by ID (the service's candidates' order), and the
 * addresses `searchPlayers` finds, in order. `many` holds more matches than `SEARCH_LIMIT`.
 */
function playerSearch() {
  const lists: Record<string, [string, string | null][]> = {
    names: [
      ["0x1", "ChillyNewt46"],
      ["0x2", "Old Tom Cobble"],
      ["0x3", "millstone_mara"],
      ["0x4", "kestrel.eth"],
      ["0x5", "Newton"],
      ["0x6", null],
      ["0x7", "tom"],
      ["0x8", "İstanbul Tom"],
      ["0x9", "ÉCLAIR newt"],
      ["0xa", "ΣΑΣ tomΣ"],
      ["0xb", "46er"],
      ["0x10", "Tomato"],
    ],
    many: Array.from({ length: 25 }, (_, i) => [`0x${(i + 1).toString(16)}`, i % 2 ? `Pine ${i}` : `Old Pine ${i}`]),
  };
  const queries: Record<string, string[]> = {
    names: ["newt", "NEWT", "46", "tom c", "  tom \t  c ", "ewt", "", "   ", "tom", "mara", "eth", "é", "éclair n", "i", "i̇stanbul", "bul", "σας", "ς", "0x5", " 0X05 ", "0x6", "0x0b", "0x99", "0x", "0xg", `0x${"0".repeat(63)}7`, `0x${"0".repeat(64)}7`, "x6"],
    many: ["pine", "old", "1"],
  };
  const cases = Object.entries(queries).flatMap(([list, qs]) => {
    const players = lists[list]!.map(([address, name]) => ({ address, name }));
    return qs.map((query) => ({ list, query, found: searchPlayers(players, query).map((p) => p.address) }));
  });
  return { lists, cases };
}

/** The code point ranges where `test` holds. */
function ranges(test: (c: string) => boolean): [number, number][] {
  const out: [number, number][] = [];
  for (let c = 0; c <= 0x10ffff; c++) {
    if ((c < 0xd800 || c > 0xdfff) && test(String.fromCodePoint(c))) {
      const last = out[out.length - 1];
      if (last && last[1] === c - 1) last[1] = c;
      else out.push([c, c]);
    }
  }
  return out;
}

/**
 * `filterWords`' Unicode as the engine has it, for `protocol`'s `filter_words`: a word character (`\p{L}` or `\p{N}`), and each
 * cased code point mapped to the least of those its `/iu` match takes as equal (each pair checked by the engine).
 */
export function textTables(): string {
  const word = ranges((c) => /^[\p{L}\p{N}]$/u.test(c));
  // Classes of code points the `/iu` match takes as equal: each cased one joined to its case mappings when the match agrees,
  // then the classes whose representatives match (as U+0390 and U+1FD3, which no mapping joins).
  const parent = new Map<number, number>();
  const find = (c: number): number => (parent.has(c) && parent.get(c) !== c ? find(parent.get(c)!) : c);
  const join = (a: number, b: number) => parent.set(Math.max(find(a), find(b)), Math.min(find(a), find(b)));
  const equal = (a: string, b: string) => new RegExp(`^${b.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}$`, "iu").test(a);
  for (const [lo, hi] of ranges((c) => c.toUpperCase() !== c || c.toLowerCase() !== c)) {
    for (let c = lo; c <= hi; c++) {
      const s = String.fromCodePoint(c);
      if (!parent.has(c)) parent.set(c, c);
      for (const m of [s.toUpperCase(), s.toLowerCase(), s.toUpperCase().toLowerCase()]) {
        if ([...m].length === 1 && m !== s && equal(s, m)) join(c, m.codePointAt(0)!);
      }
    }
  }
  const roots = [...new Set([...parent.keys()].map(find))].map((c) => String.fromCodePoint(c));
  for (const a of roots) for (const b of roots) if (a < b && equal(a, b)) join(a.codePointAt(0)!, b.codePointAt(0)!);
  const fold = [...parent.keys()].map((c): [number, number] => [c, find(c)]).filter(([c, to]) => c !== to).sort((a, b) => a[0] - b[0]);
  const rows = (pairs: [number, number][]) =>
    pairs.map(([a, b]) => `(0x${a.toString(16)}, 0x${b.toString(16)}),`).reduce((lines, pair, i) => (i % 8 ? lines.slice(0, -1).concat(`${lines.at(-1)} ${pair}`) : lines.concat(`    ${pair}`)), [] as string[]);
  return [
    "// Generated by packages/game-core/scripts/social-rules.ts from the JavaScript engine's Unicode (#1233): `filter_words`",
    "// reads its tables, so it masks as game-core's `filterWords` does. Do not edit by hand.",
    "",
    "/// The ranges of `\\p{L}` and `\\p{N}`.",
    "#[rustfmt::skip]",
    "pub(crate) const WORD: &[(u32, u32)] = &[",
    ...rows(word),
    "];",
    "",
    "/// Each cased code point and the least code point its case-insensitive match takes as equal, by code point.",
    "#[rustfmt::skip]",
    "pub(crate) const FOLD: &[(u32, u32)] = &[",
    ...rows(fold),
    "];",
    "",
  ].join("\n");
}

/** The fixture: `config` is `/v1/config`'s answer but `word_list_version` (the service's own, not a rule's). */
export function socialRules() {
  return {
    about:
      "Generated by packages/game-core/scripts/social-rules.ts from game-core's social constants and refusal functions; compared with the social service's GET /v1/config (#1231). Do not edit by hand.",
    config: {
      chat_message_max: CHAT_MESSAGE_MAX,
      chat_world_min_level: CHAT_WORLD_MIN_LEVEL,
      chat_world_interval_s: CHAT_WORLD_INTERVAL_S,
      chat_world_per_minute: CHAT_WORLD_PER_MINUTE,
      chat_interval_s: CHAT_INTERVAL_S,
      chat_page_size: CHAT_PAGE_SIZE,
      follow_limit: FOLLOW_LIMIT,
      guild_max_members: GUILD_MAX_MEMBERS,
      guild_name_min: GUILD_NAME_MIN,
      guild_name_max: GUILD_NAME_MAX,
      guild_description_max: GUILD_DESCRIPTION_MAX,
      guild_announcement_max: GUILD_ANNOUNCEMENT_MAX,
      guild_request_message_max: GUILD_REQUEST_MESSAGE_MAX,
      guild_kick_reason_max: GUILD_KICK_REASON_MAX,
      guild_kick_cooldown_s: GUILD_KICK_COOLDOWN_S,
      guild_invite_ttl_s: GUILD_INVITE_TTL_S,
      guild_rights: { ...GUILD_RIGHTS },
      online_window_s: ONLINE_WINDOW_S,
      chat_retention_world_s: CHAT_RETENTION_S.world,
      chat_retention_guild_s: CHAT_RETENTION_S.guild,
      chat_retention_private_s: CHAT_RETENTION_S.private,
    },
    cases: cases(),
    world: world(),
    follow: follow(),
    search: playerSearch(),
  };
}

if (import.meta.main) {
  writeFileSync(SOCIAL_RULES_TARGET, `${JSON.stringify(socialRules(), null, 2)}\n`);
  writeFileSync(TEXT_TABLES_TARGET, textTables());
}
