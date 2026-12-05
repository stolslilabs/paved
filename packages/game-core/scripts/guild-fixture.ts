// Generates `contracts/fixtures/guild.json` (#1195, C3; `docs/architecture/social.md`, section 7): the guild rules as game-core
// writes them (`social/guild.ts`), for the contracts' `paved::tests::guild` and game-core's `__tests__/guild-parity.test.ts`, which
// both read it. The contract's pure rules (`contracts/src/guild/rules.cairo`) answer each case with a reason code; the reasons and
// the contract's error of each are part of the file (`reasons[i]` and `errors[i]` are code `i + 1`; 0 is allowed).
//
// - `names`: names in their normal form (the client sends `normalGuildName`'s; the contract refuses any other), with
//   `name_reasons` (`guildNameRefusal`, the name index empty) and `name_keys` (`guildNameKey`, "" when refused);
// - `cases`: rows of `CASE_WIDTH` numbers, `[function, a0 .. a7, reason]`, one function of `guild.ts` per id (`FN`), its
//   arguments as listed there.
// Deterministic: run it again and the file is the same.
//
//   cd packages/game-core && bun scripts/guild-fixture.ts

import { writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  GUILD_CREATE_COOLDOWN_S,
  GUILD_CREATE_MIN_LEVEL,
  GUILD_EMBLEM_COLOURS,
  GUILD_EMBLEM_ICONS,
  GUILD_INVITE_TTL_S,
  GUILD_KICK_COOLDOWN_S,
  GUILD_MAX_CROWNS_REQUIRED,
  GUILD_MAX_MEMBERS,
  GUILD_RANKS,
  type GuildJoinType,
  type GuildRank,
  type GuildRefusal,
  acceptInvitationRefusal,
  acceptRequestRefusal,
  createGuildRefusal,
  demoteRefusal,
  editSettingsRefusal,
  guildNameKey,
  guildNameRefusal,
  guildSettingsInvalid,
  inviteRefusal,
  joinRefusal,
  kickRefusal,
  leaveRefusal,
  makeLeaderRefusal,
  normalGuildName,
  promoteRefusal,
  requirementsUnmet,
} from "../src/social/guild";
import { LEVEL_CAP } from "../src/rules/xp";

/** The reasons the contract answers, code `i + 1` each, and its error of each (`'Guild: ...'`, at most 31 characters). */
export const GUILD_REASONS: readonly (readonly [GuildRefusal, string])[] = [
  ["in-guild", "Guild: already in a guild"],
  ["not-in-guild", "Guild: not a member"],
  ["member-already", "Guild: member already"],
  ["name-length", "Guild: name length"],
  ["name-chars", "Guild: name chars"],
  ["name-taken", "Guild: name taken"],
  ["emblem", "Guild: emblem"],
  ["join-type", "Guild: join type"],
  ["requirements", "Guild: requirements"],
  ["full", "Guild: full"],
  ["level-low", "Guild: level too low"],
  ["crowns-low", "Guild: crowns too low"],
  ["by-request", "Guild: by request"],
  ["invite-only", "Guild: invite only"],
  ["rank", "Guild: rank too low"],
  ["rank-not-above", "Guild: rank not above"],
  ["self", "Guild: self"],
  ["kick-cooldown", "Guild: kick too soon"],
  ["top-rank", "Guild: top rank"],
  ["bottom-rank", "Guild: bottom rank"],
  ["leader-must-transfer", "Guild: leader must transfer"],
  ["invite-expired", "Signed: expired"],
  ["create-too-soon", "Guild: create too soon"],
  ["not-found", "Guild: not found"],
];

/** The functions of `cases`, by id. */
export const FN = {
  /** `guildSettingsInvalid`: icon, primary, secondary, charge, join type (1 Open, 2 By request, 3 Invite only, else none), level, crowns. */
  settings: 1,
  /** `createGuildRefusal` (a valid draft, with the contract's limits): in a guild (0, 1), level, created before (0, 1), when, now. */
  create: 2,
  /** `joinRefusal`: the player's guild (0 none), the guild's id, join type, members, minimum level, minimum crowns, level, crowns. */
  join: 3,
  /** `acceptRequestRefusal`: the actor's rank, the guild's members, the applicant in a guild (0, 1). */
  acceptRequest: 4,
  /** `inviteRefusal` (not blocked, not invited): the actor's rank, the target in this guild (0, 1), the guild's members. */
  invite: 5,
  /** `acceptInvitationRefusal` (leaving confirmed): sent at, now, the guild's members, in a guild (0, 1), rank, that guild's members. */
  acceptInvitation: 6,
  /** `kickRefusal`: the target is the actor (0, 1), the actor's rank, kicked before (0, 1), when, the target's rank, now. */
  kick: 7,
  /** `promoteRefusal`: the target is the actor (0, 1), the actor's rank, the target's rank. */
  promote: 8,
  /** `demoteRefusal`: as `promote`. */
  demote: 9,
  /** `makeLeaderRefusal`: the target is the actor (0, 1), the actor's rank. */
  makeLeader: 10,
  /** `leaveRefusal`: the rank, the guild's members. */
  leave: 11,
  /** `editSettingsRefusal` (valid settings): the actor's rank. */
  editSettings: 12,
  /** `requirementsUnmet`: level, crowns, minimum level, minimum crowns. */
  requirements: 13,
} as const;

/** A row: the function, eight arguments, the reason. */
export const CASE_WIDTH = 10;

const JOIN_TYPES: readonly GuildJoinType[] = ["open", "request", "invite"];
const joinTypeOf = (n: number): GuildJoinType => JOIN_TYPES[n - 1] ?? ("none" as GuildJoinType);
const rankOf = (n: number): GuildRank => n as GuildRank;

/** A reason's code: 0 allowed, else its place in `GUILD_REASONS` plus one. */
export function reasonCode(refusal: GuildRefusal | null): number {
  if (refusal === null) return 0;
  const code = GUILD_REASONS.findIndex(([r]) => r === refusal);
  if (code < 0) throw new Error(`guild-fixture: no code for ${refusal}`);
  return code + 1;
}

const settings = (icon: number, primary: number, secondary: number, charge: number, joinType: number, level: number, crowns: number) => ({
  emblem: { icon, primary, secondary, charge },
  description: "",
  joinType: joinTypeOf(joinType),
  requirements: { level, crowns },
});

const DRAFT = { ...settings(0, 0, 0, 8, 1, 0, 0), name: "Iron Quay" };

/** The names: lengths, characters, cases, spaces inside. Each in its normal form. */
const NAMES: readonly string[] = [
  "Ab",
  "Abc",
  "Iron Quay",
  "iron quay",
  "IRON QUAY",
  "A1 B2 C3",
  "0123456789",
  "Twenty Characters Ok",
  "Twenty One Characters",
  "Way Too Long For A Guild Name",
  "Hyphen-Name",
  "Under_score",
  "Dot.Name",
  "Zz9",
  "AZaz09",
  "Tab\tName",
  "Ümlaut",
  "@@@",
];

function row(fn: number, args: number[], refusal: GuildRefusal | null): number[] {
  if (args.length > CASE_WIDTH - 2) throw new Error("guild-fixture: too many arguments");
  return [fn, ...args, ...Array(CASE_WIDTH - 2 - args.length).fill(0), reasonCode(refusal)];
}

function cases(): number[][] {
  const rows: number[][] = [];
  const R = GUILD_RANKS;
  // Settings: each field at its bounds and past them
  for (const [icon, primary, secondary, charge] of [
    [0, 0, 0, 0],
    [GUILD_EMBLEM_ICONS - 1, GUILD_EMBLEM_COLOURS - 1, GUILD_EMBLEM_COLOURS - 1, GUILD_EMBLEM_COLOURS - 1],
    [GUILD_EMBLEM_ICONS, 0, 0, 0],
    [0, GUILD_EMBLEM_COLOURS, 0, 0],
    [0, 0, GUILD_EMBLEM_COLOURS, 0],
    [0, 0, 0, GUILD_EMBLEM_COLOURS],
  ]) {
    for (const joinType of [0, 1, 2, 3, 4]) {
      for (const [level, crowns] of [
        [0, 0],
        [LEVEL_CAP, GUILD_MAX_CROWNS_REQUIRED],
        [LEVEL_CAP + 1, 0],
        [0, GUILD_MAX_CROWNS_REQUIRED + 1],
      ]) {
        const args = [icon!, primary!, secondary!, charge!, joinType, level!, crowns!];
        rows.push(row(FN.settings, args, guildSettingsInvalid(settings(icon!, primary!, secondary!, charge!, joinType, level!, crowns!))));
      }
    }
  }
  // Create: in a guild, the level around its minimum, the delay around its end
  const now = 10_000_000;
  for (const inGuild of [0, 1]) {
    for (const level of [1, GUILD_CREATE_MIN_LEVEL, LEVEL_CAP]) {
      for (const [before, at] of [
        [0, 0],
        [1, now - GUILD_CREATE_COOLDOWN_S + 1],
        [1, now - GUILD_CREATE_COOLDOWN_S],
        [1, 0],
      ]) {
        const limits = { level, lastCreatedAt: before ? at! : null, now };
        rows.push(row(FN.create, [inGuild, level, before!, at!, now], createGuildRefusal({ guild: inGuild ? 7 : null }, DRAFT, undefined, limits)));
      }
    }
  }
  // Join: every join type, the count around full, the requirements around the player's
  for (const playerGuild of [0, 7, 9]) {
    for (const joinType of [1, 2, 3]) {
      for (const members of [1, GUILD_MAX_MEMBERS - 1, GUILD_MAX_MEMBERS]) {
        for (const [minLevel, minCrowns, level, crowns] of [
          [0, 0, 1, 0],
          [5, 0, 4, 9_999],
          [5, 0, 5, 0],
          [0, 300, 20, 299],
          [0, 300, 1, 300],
          [5, 300, 4, 299],
        ]) {
          const player = { guild: playerGuild || null, level: level!, crowns: crowns! };
          const guild = { id: 7, joinType: joinTypeOf(joinType), requirements: { level: minLevel!, crowns: minCrowns! }, members };
          rows.push(row(FN.join, [playerGuild, 7, joinType, members, minLevel!, minCrowns!, level!, crowns!], joinRefusal(player, guild)));
        }
      }
    }
  }
  // Accept a request, invite: every rank, the count around full
  for (const actor of R) {
    for (const members of [1, GUILD_MAX_MEMBERS - 1, GUILD_MAX_MEMBERS]) {
      for (const flag of [0, 1]) {
        rows.push(row(FN.acceptRequest, [actor, members, flag], acceptRequestRefusal(actor, { members }, { guild: flag ? 3 : null })));
        const target = { guild: flag ? 7 : null, blockedInviter: false, invited: false };
        rows.push(row(FN.invite, [actor, flag, members], inviteRefusal(actor, { id: 7, members }, target)));
      }
    }
  }
  // Accept an invitation: around its expiry, the count around full, from no guild or another, as every rank there
  const sentAt = 5_000_000;
  for (const t of [sentAt, sentAt + GUILD_INVITE_TTL_S - 1, sentAt + GUILD_INVITE_TTL_S]) {
    for (const members of [1, GUILD_MAX_MEMBERS]) {
      rows.push(row(FN.acceptInvitation, [sentAt, t, members, 0, 0, 0], acceptInvitationRefusal({ sentAt }, t, { members }, { guild: null, rank: null, members: 0 }, true)));
      for (const rank of R) {
        for (const own of [1, 2]) {
          const player = { guild: 3, rank, members: own };
          rows.push(row(FN.acceptInvitation, [sentAt, t, members, 1, rank, own], acceptInvitationRefusal({ sentAt }, t, { members }, player, true)));
        }
      }
    }
  }
  // Kick, promote, demote, make leader: every pair of ranks, the actor themself, the officers' delay
  for (const actor of R) {
    for (const target of R) {
      for (const self of [0, 1]) {
        if (self && target !== actor) continue;
        const a = { address: "0xa", rank: actor };
        const b = { address: self ? "0xa" : "0xb", rank: target };
        for (const [before, at] of [
          [0, 0],
          [1, now - GUILD_KICK_COOLDOWN_S + 1],
          [1, now - GUILD_KICK_COOLDOWN_S],
        ]) {
          rows.push(row(FN.kick, [self, actor, before!, at!, target, now], kickRefusal({ ...a, lastKick: before ? at! : null }, b, now)));
        }
        rows.push(row(FN.promote, [self, actor, target], promoteRefusal(a, b)));
        rows.push(row(FN.demote, [self, actor, target], demoteRefusal(a, b)));
      }
    }
    for (const self of [0, 1]) {
      rows.push(row(FN.makeLeader, [self, actor], makeLeaderRefusal({ address: "0xa", rank: actor }, { address: self ? "0xa" : "0xb", rank: rankOf(0) })));
    }
    for (const members of [1, 2, GUILD_MAX_MEMBERS]) rows.push(row(FN.leave, [actor, members], leaveRefusal(actor, members)));
    rows.push(row(FN.editSettings, [actor], editSettingsRefusal(actor, DRAFT)));
  }
  // Requirements: each side of each bound
  for (const [level, crowns, minLevel, minCrowns] of [
    [1, 0, 0, 0],
    [1, 0, 1, 0],
    [1, 0, 2, 0],
    [20, 10_000, 20, 10_000],
    [19, 10_000, 20, 10_000],
    [20, 9_999, 20, 10_000],
    [3, 5, 4, 6],
  ]) {
    rows.push(row(FN.requirements, [level!, crowns!, minLevel!, minCrowns!], requirementsUnmet({ level: level!, crowns: crowns! }, { level: minLevel!, crowns: minCrowns! })));
  }
  return rows;
}

/** The fixture as game-core computes it. */
export function guildFixture() {
  const names = NAMES.map(normalGuildName);
  const nameReasons = names.map((n) => reasonCode(guildNameRefusal(n)));
  return {
    version: 1,
    reasons: GUILD_REASONS.map(([r]) => r),
    errors: GUILD_REASONS.map(([, e]) => e),
    names,
    name_reasons: nameReasons,
    name_keys: names.map((n, i) => (nameReasons[i] === 0 ? guildNameKey(n) : "")),
    cases: cases().flat(),
  };
}

if (import.meta.main) {
  const here = dirname(fileURLToPath(import.meta.url));
  const path = resolve(here, "../../../contracts/fixtures/guild.json");
  const fixture = guildFixture();
  // Keys in alphabetical order (the contracts' `read_json` reads them so), one array a line
  const body = Object.keys(fixture)
    .sort()
    .map((key) => `  "${key}": ${JSON.stringify((fixture as Record<string, unknown>)[key])}`)
    .join(",\n");
  writeFileSync(path, `{\n${body}\n}\n`);
  console.log(`wrote ${path}`);
}
