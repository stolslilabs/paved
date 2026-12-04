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
  EMPTY_GRAPH,
  followPlayer,
  removeFollower,
  unblockPlayer,
  unfollowPlayer,
  type FollowGraph,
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
  type GuildRank,
  type GuildSettings,
} from "../src/social";

const HERE = dirname(fileURLToPath(import.meta.url));
export const SOCIAL_RULES_TARGET = resolve(HERE, "../../../services/fixtures/social-rules.json");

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

type FollowOp = "follow" | "unfollow" | "removeFollower" | "block" | "unblock";

/** The follows' scenarios (#1232): each a list of writes `[op, player, target]` on an empty graph, in order. */
const FOLLOW_SCENARIOS: [string, [FollowOp, string, string][]][] = [
  ["a follow, again, then two unfollows", [["follow", "0xa", "0xb"], ["follow", "0xa", "0xb"], ["unfollow", "0xa", "0xb"], ["unfollow", "0xa", "0xb"]]],
  ["oneself", [["follow", "0xa", "0xa"], ["block", "0xa", "0xa"], ["unfollow", "0xa", "0xa"], ["unblock", "0xa", "0xa"]]],
  [
    "a block ends both follows and stops both, until it is undone",
    [
      ["follow", "0xa", "0xb"], ["follow", "0xb", "0xa"], ["follow", "0xc", "0xa"], ["block", "0xa", "0xb"], ["follow", "0xa", "0xb"],
      ["follow", "0xb", "0xa"], ["block", "0xa", "0xb"], ["unfollow", "0xc", "0xa"], ["unblock", "0xa", "0xb"], ["unblock", "0xa", "0xb"],
      ["unfollow", "0xb", "0xa"], ["follow", "0xb", "0xa"],
    ],
  ],
  ["a block with no follow, and both ways", [["block", "0xa", "0xb"], ["block", "0xb", "0xa"], ["unblock", "0xa", "0xb"], ["follow", "0xa", "0xb"], ["unblock", "0xb", "0xa"], ["follow", "0xa", "0xb"]]],
  ["removing a follower", [["follow", "0xb", "0xa"], ["removeFollower", "0xa", "0xb"], ["removeFollower", "0xa", "0xb"], ["follow", "0xb", "0xa"]]],
];

/** Each scenario with game-core's answer to each write: `changed`, `no-op`, or the refusal's code. */
function followScenarios() {
  return FOLLOW_SCENARIOS.map(([about, writes]) => {
    let graph: FollowGraph = EMPTY_GRAPH;
    const steps = writes.map(([op, player, target], at) => {
      const write =
        op === "follow" ? followPlayer(graph, player, target, at)
        : op === "block" ? blockPlayer(graph, player, target, at)
        : op === "unfollow" ? unfollowPlayer(graph, player, target)
        : op === "unblock" ? unblockPlayer(graph, player, target)
        : removeFollower(graph, player, target);
      if (write.ok) graph = write.graph;
      return { op, player, target, answer: write.ok ? (write.changed ? "changed" : "no-op") : write.reason };
    });
    return { about, steps };
  });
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
    follows: followScenarios(),
  };
}

if (import.meta.main) writeFileSync(SOCIAL_RULES_TARGET, `${JSON.stringify(socialRules(), null, 2)}\n`);
