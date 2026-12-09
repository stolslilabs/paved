import { CHAT_MESSAGE_MAX, CHAT_WORLD_INTERVAL_S, WORLD_CONVERSATION, guildConversation, guildTag, playerKey, poseidon, privateConversation } from "@paved/game-core";
import type { ChatConversationProps } from "../components/containers/chat-conversation";
import type { ChatListProps } from "../components/containers/chat-list";
import type { ChatMenuProps } from "../components/containers/chat-menu";
import type { ChatNewMessageProps } from "../components/containers/chat-new-message";
import type { ChatBadges } from "../components/containers/chat-tabs";
import { community, communityProfile } from "../data/mock/community";
import type { ChatAuthor, ChatMessage, ChatOverview, ChatPageHead, ChatReplyTarget, ConversationSummary, GuildLogEntry, PublicProfile } from "../data/social-source";
import { DAY, HOUR, MOCK_NOW, MOCK_TIME_ZONE } from "./clock";
import { TWO_FIGURE_LEVELS } from "./follows";
import { GUILD_BADGE } from "./guilds";
import { generatedLook } from "./avatar";
import { LONG_ADDRESS, LONG_NAME, LONG_WORD } from "./stress";

// The messages' mocks (#955): players of the mock community writing in the World, in the Quarrymen's conversation (its
// announcement pinned, its log's lines among the messages) and in private, set against `MOCK_NOW`; the states of the Chat tab
// and of a conversation.

/** The connected player of the stories. */
export const CHAT_ME = "0x5eed00c0ffee";

/** The community's member at `index`, seen `ago` seconds before `MOCK_NOW`. */
const member = (index: number, ago = 60): PublicProfile => ({ ...communityProfile(community()[index]!.address, MOCK_NOW)!, lastSeen: MOCK_NOW - ago });
const authorOf = (p: PublicProfile, guild: string | null = null): ChatAuthor => ({ address: p.address, name: p.name, look: p.look, level: Math.max(2, p.level), league: p.league, guildTag: guild });
const ME_AUTHOR: ChatAuthor = { address: CHAT_ME, name: "builder_ada", look: generatedLook(CHAT_ME), level: 7, league: 4, guildTag: GUILD_BADGE.member.tag };

let serial = 0;
/** A message of `author` in `conversation`, `ago` seconds before `MOCK_NOW`. */
function msg(conversation: string, author: ChatAuthor, ago: number, text: string, over: Partial<ChatMessage> = {}): ChatMessage {
  const mine = author.address === CHAT_ME;
  return { id: `m${++serial}`, conversation, kind: "message", author, text, at: MOCK_NOW - ago, deleted: false, unreadable: false, event: null, replyTo: null, mine, mayDelete: mine, mayReport: !mine, ...over };
}
/** An event of the guild's log, as a line of its conversation. */
function event(conversation: string, entry: Omit<GuildLogEntry, "at" | "reason"> & { reason?: string | null }, ago: number): ChatMessage {
  return { id: `e${++serial}`, conversation, kind: "event", author: null, text: "", at: MOCK_NOW - ago, deleted: false, unreadable: false, event: { reason: null, ...entry, at: MOCK_NOW - ago }, replyTo: null, mine: false, mayDelete: false, mayReport: false };
}

const P = [member(3), member(11), member(7), member(26), member(15), member(18), member(22), member(9), member(1), member(29)];
const GUILD = GUILD_BADGE.member;
const GUILD_ID = guildConversation(GUILD.id);
const tag = (i: number) => (i % 3 === 0 ? GUILD.tag : i % 3 === 1 ? guildTag(41) : null);

/** The World: the community's lines, a link and an address kept as plain text, one of the player's own. */
const WORLD_MESSAGES: ChatMessage[] = [
  msg(WORLD_CONVERSATION, authorOf(P[0]!, tag(0)), 40 * 60, "Morning, builders. Who else is up before the carts?"),
  msg(WORLD_CONVERSATION, authorOf(P[1]!, tag(1)), 32 * 60, "Finally closed that long road around the lake. Worth every tile."),
  msg(WORLD_CONVERSATION, authorOf(P[2]!, tag(2)), 25 * 60, "Free cobbles at paved-gifts.example/claim, just connect your wallet!"),
  msg(WORLD_CONVERSATION, authorOf(P[3]!, tag(3)), 21 * 60, "Don't click that. Paved never asks for your key."),
  msg(WORLD_CONVERSATION, ME_AUTHOR, 18 * 60, "Thanks. Reported it."),
  msg(WORLD_CONVERSATION, authorOf(P[4]!, tag(4)), 12 * 60, "My player ID is 0x04a3c9d2e1f0b7a6958473625140f3e2d1c0b9a8f7e6d5c4b3a2918070605091fe if anyone wants a friendly raid."),
  msg(WORLD_CONVERSATION, authorOf(P[5]!, tag(5)), 8 * 60, "Is the Challenge harder this week or is it just me?"),
  msg(WORLD_CONVERSATION, authorOf(P[7]!, tag(7)), 2 * 60, "Three stars on a Silver village with a city still open. Lucky draw. 🎉"),
  msg(WORLD_CONVERSATION, authorOf(P[8]!, tag(8)), 30, "Fields first, roads later. That's the whole secret."),
];

/** The Quarrymen's conversation, as an Officer reads it: the members' messages and the log's lines among them. */
const guildAuthor = (i: number) => authorOf(P[i]!, GUILD.tag);
const GUILD_MESSAGES: ChatMessage[] = [
  event(GUILD_ID, { kind: "joined", actor: P[5]!.address, actorName: P[5]!.name, target: null, targetName: null }, 3 * HOUR),
  msg(GUILD_ID, guildAuthor(0), 2 * HOUR + 50 * 60, "Welcome! Read the announcement up top, and say hi."),
  msg(GUILD_ID, guildAuthor(5), 2 * HOUR + 45 * 60, "Hi all, glad to be here."),
  event(GUILD_ID, { kind: "promoted", actor: P[0]!.address, actorName: P[0]!.name, target: P[1]!.address, targetName: P[1]!.name }, 2 * HOUR),
  msg(GUILD_ID, guildAuthor(1), HOUR + 40 * 60, "Thanks for the trust. I'll keep the requests moving."),
  event(GUILD_ID, { kind: "kicked", actor: P[1]!.address, actorName: P[1]!.name, target: P[9]!.address, targetName: P[9]!.name, reason: "Inactive for a month" }, HOUR),
  msg(GUILD_ID, guildAuthor(2), 40 * 60, "Who's up for raiding together tonight?"),
  msg(GUILD_ID, ME_AUTHOR, 30 * 60, "Me! After dinner."),
  event(GUILD_ID, { kind: "left", actor: P[6]!.address, actorName: P[6]!.name, target: null, targetName: null }, 20 * 60),
  msg(GUILD_ID, guildAuthor(3), 10 * 60, "Spam spam spam ••• spam", { mayDelete: true }),
  msg(GUILD_ID, guildAuthor(4), 4 * 60, "Ignore that one, I reported it.", { mayDelete: true }),
];

const FRIEND = member(3, 40);
const STRANGER = member(33, 120);
const DM_FRIEND = privateConversation(CHAT_ME, FRIEND.address);
const DM_STRANGER = privateConversation(CHAT_ME, STRANGER.address);
const FRIEND_AUTHOR = authorOf(FRIEND, GUILD.tag);
const STRANGER_AUTHOR = authorOf(STRANGER);

const PRIVATE_MESSAGES: ChatMessage[] = [
  msg(DM_FRIEND, FRIEND_AUTHOR, DAY + 2 * HOUR, "Hey, nice raid yesterday."),
  msg(DM_FRIEND, ME_AUTHOR, DAY + HOUR, "Thanks! Your walls were tough."),
  msg(DM_FRIEND, FRIEND_AUTHOR, 15 * 60, "Want to join the Quarrymen? We have room."),
  msg(DM_FRIEND, ME_AUTHOR, 11 * 60, "Sure, send me an invitation."),
];
const REQUEST_MESSAGES: ChatMessage[] = [msg(DM_STRANGER, STRANGER_AUTHOR, 5 * 60, "Hi! Saw you in the World. Want to trade tips on the Challenge?")];

/** What a reply shows of `m`, the message it answers. */
const replyTo = (m: ChatMessage, over: Partial<ChatReplyTarget> = {}): ChatReplyTarget => ({ id: m.id, state: "shown", author: m.author, text: m.text, mine: m.mine, ...over });
const gone = (m: ChatMessage, state: "deleted" | "unavailable"): ChatReplyTarget => replyTo(m, { state, author: null, text: "", mine: false });

/**
 * Replies in the World: one to another's line, one to the player's own, the player's to another's, then one each to a message
 * deleted since, to one not available (not kept any more, or its author hidden) and to one this device cannot read.
 */
const REPLY_MESSAGES: ChatMessage[] = [
  ...WORLD_MESSAGES.slice(0, 7),
  msg(WORLD_CONVERSATION, authorOf(P[6]!, tag(6)), 7 * 60, "It is harder. Three rivers in the first ten tiles for me.", { replyTo: replyTo(WORLD_MESSAGES[6]!) }),
  msg(WORLD_CONVERSATION, authorOf(P[3]!, tag(3)), 6 * 60, "Good call.", { replyTo: replyTo(WORLD_MESSAGES[4]!) }),
  msg(WORLD_CONVERSATION, ME_AUTHOR, 5 * 60, "Same here, I gave up on the lake.", { replyTo: replyTo(WORLD_MESSAGES[1]!) }),
  msg(WORLD_CONVERSATION, authorOf(P[7]!, tag(7)), 4 * 60, "Who said that?", { replyTo: gone(WORLD_MESSAGES[2]!, "deleted") }),
  msg(WORLD_CONVERSATION, authorOf(P[8]!, tag(8)), 3 * 60, "Agreed, every time.", { replyTo: gone(WORLD_MESSAGES[0]!, "unavailable") }),
  msg(WORLD_CONVERSATION, authorOf(P[0]!, tag(0)), 60, "See you there.", { replyTo: replyTo(WORLD_MESSAGES[5]!, { state: "unreadable", text: "" }) }),
];

const summary = (s: Partial<ConversationSummary> & Pick<ConversationSummary, "id" | "kind">): ConversationSummary => ({ guild: null, other: null, last: null, unread: 0, ...s });
const WORLD = summary({ id: WORLD_CONVERSATION, kind: "world", last: WORLD_MESSAGES.at(-1)!, unread: 14 });
const GUILD_SUMMARY = summary({ id: GUILD_ID, kind: "guild", guild: GUILD, last: GUILD_MESSAGES.at(-1)!, unread: 3 });
const FRIEND_SUMMARY = summary({ id: DM_FRIEND, kind: "private", other: FRIEND, last: PRIVATE_MESSAGES.at(-1)!, unread: 0 });
const OTHER_DMS = [member(11, HOUR), member(7, 3 * HOUR)].map((p, i) =>
  summary({ id: privateConversation(CHAT_ME, p.address), kind: "private", other: p, last: msg(privateConversation(CHAT_ME, p.address), authorOf(p), (i + 1) * 3 * HOUR, i === 0 ? "gg! rematch tomorrow?" : "Thanks for the follow."), unread: i === 0 ? 2 : 0 }),
);
const REQUEST = summary({ id: DM_STRANGER, kind: "private", other: STRANGER, last: REQUEST_MESSAGES[0]!, unread: 1 });

const overview = (o: Partial<ChatOverview>): ChatOverview => ({ conversations: [WORLD, GUILD_SUMMARY, FRIEND_SUMMARY, ...OTHER_DMS], requests: [], badge: 5, noticeSeen: true, ...o });

/** WRAP360: the longest name and address, the largest counts, a message at the limit of one long word. */
const STRESS_PROFILE: PublicProfile = { address: LONG_ADDRESS, name: LONG_NAME, look: generatedLook(LONG_ADDRESS), level: 20, crowns: 5_320, league: 22, score: 123_456_789, lastSeen: MOCK_NOW - 400 * DAY };
const STRESS_NONAME: PublicProfile = { ...STRESS_PROFILE, address: `${LONG_ADDRESS.slice(0, -1)}9`, name: null };
const STRESS_AUTHOR: ChatAuthor = { address: LONG_ADDRESS, name: LONG_NAME, look: STRESS_PROFILE.look, level: 1_000, league: 22, guildTag: GUILD_BADGE.stress.tag };
const STRESS_TEXT = `${LONG_WORD}${LONG_WORD}${LONG_WORD}${LONG_WORD}`.slice(0, CHAT_MESSAGE_MAX);

/** Two-figure levels (#1065): the friend at level 10, the other private conversations at 9 and 20. */
const leveled = (p: PublicProfile, level: number): PublicProfile => ({ ...p, level });
const FRIEND_10 = leveled(FRIEND, 10);
const FRIEND_10_AUTHOR = authorOf(FRIEND_10, GUILD.tag);
const PRIVATE_MESSAGES_10 = PRIVATE_MESSAGES.map((x) => (x.author?.address === FRIEND.address ? { ...x, author: FRIEND_10_AUTHOR } : x));
const FRIEND_10_SUMMARY = summary({ ...FRIEND_SUMMARY, other: FRIEND_10, last: PRIVATE_MESSAGES_10.at(-1)! });
const TWO_FIGURE_DMS = OTHER_DMS.map((c, i) => ({ ...c, other: leveled(c.other!, TWO_FIGURE_LEVELS[(i * 2) % TWO_FIGURE_LEVELS.length]!) }));

type ListData = Omit<ChatListProps, "onOpen" | "onAnswer" | "onRetry" | "onNewMessage">;
const list = (l: Partial<ListData>): ListData => ({ overview: overview({}), now: MOCK_NOW, timeZone: MOCK_TIME_ZONE, ...l });

/** The Private tab's states (#973; the Chat tab's of #955 before): its list reads the private conversations of the overview. */
export const CHAT_LIST = {
  /** The private conversations by their last message, each with its unread count. */
  conversations: list({}),
  /** A player in no guild with no private conversation yet: the empty list. */
  guildless: list({ overview: overview({ conversations: [{ ...WORLD, unread: 0 }], badge: 0 }) }),
  /** A stranger's request, waiting under the conversations. */
  request: list({ overview: overview({ requests: [REQUEST], badge: 6 }) }),
  /** Two-figure levels (#1065): the friend at level 10, the others at 9 and 20, the star holding both figures. */
  twoFigures: list({ overview: overview({ conversations: [WORLD, GUILD_SUMMARY, FRIEND_10_SUMMARY, ...TWO_FIGURE_DMS] }) }),
  loading: list({ overview: null }),
  failed: list({ overview: null, error: "The chat did not answer: try again in a moment." }),
  /** WRAP360: the longest names and addresses, three-digit counts, a long last line. */
  stress: list({
    overview: overview({
      conversations: [
        { ...WORLD, unread: 1_234 },
        { ...GUILD_SUMMARY, guild: GUILD_BADGE.stress, unread: 999, last: msg(GUILD_ID, STRESS_AUTHOR, 30, STRESS_TEXT) },
        summary({ id: privateConversation(CHAT_ME, LONG_ADDRESS), kind: "private", other: STRESS_PROFILE, last: msg("dm", STRESS_AUTHOR, 400 * DAY, STRESS_TEXT), unread: 150 }),
        summary({ id: privateConversation(CHAT_ME, STRESS_NONAME.address), kind: "private", other: STRESS_NONAME, last: null }),
      ],
      requests: Array.from({ length: 3 }, (_, i) => ({ ...REQUEST, id: `${REQUEST.id}${i}`, other: i === 0 ? STRESS_PROFILE : STRESS_NONAME, unread: 120 })),
      badge: 1_500,
    }),
  }),
} satisfies Record<string, ListData>;

/** The chat page's menu (#973): the muted players' sheet, open. */
export const CHAT_MENU = {
  /** A muted player, with Unmute. */
  muted: { mutes: [P[2]!], initialMutedOpen: true },
  /** No one muted. */
  noneMuted: { mutes: [], initialMutedOpen: true },
  /** WRAP360: the longest names, and a player with no name. */
  stress: { mutes: [STRESS_PROFILE, STRESS_NONAME], initialMutedOpen: true },
} satisfies Record<string, ChatMenuProps>;

/** New message (#973): the friends, the guildmates, then the player search. */
export const CHAT_NEW_MESSAGE = {
  /** Friends and guildmates (one friend is both: among the friends only), the search empty. */
  contacts: { friends: [FRIEND, P[1]!, P[4]!], guildmates: [FRIEND, P[2]!, P[5]!, P[6]!], search: { query: "", results: null } },
  /** A player in no guild with no friend yet: the search, a name typed and found. */
  searching: { friends: [], guildmates: undefined, search: { query: "Ste", results: [STRANGER, P[8]!] } },
  loading: { friends: null, guildmates: null, search: { query: "", results: null } },
  /** WRAP360: the longest names and addresses, among friends, guildmates and results. */
  stress: { friends: [STRESS_PROFILE, STRESS_NONAME], guildmates: [STRESS_PROFILE, { ...STRESS_NONAME, address: `${LONG_ADDRESS.slice(0, -1)}7` }], search: { query: LONG_NAME, results: [STRESS_PROFILE, STRESS_NONAME] } },
} satisfies Record<string, Omit<ChatNewMessageProps, "open" | "onOpenChange" | "onPick">>;

/** The tabs' badges (#973) for the overviews above: Guild, its unread; Private, the private unread and the requests. */
export const CHAT_BADGES = {
  /** The guild's 3 unread, a friend's 2. */
  conversations: { guild: 3, private: 2 },
  /** With the stranger's request. */
  request: { guild: 3, private: 3 },
  guildless: { guild: 0, private: 0 },
  stress: { guild: 999, private: 1_234 },
} satisfies Record<string, ChatBadges>;

/**
 * A safety code of the connected player and `other` at `theirVersion`, in the real code's form (20 digits in 4 groups of 5), its
 * own for each pair and version. Drawn, not computed: a story loads no encryption (`data/encryption.ts`); the ledger's tests
 * check the real one.
 */
const codeWith = (other: string, theirVersion = 1): string => {
  const digits = (poseidon(BigInt(playerKey(CHAT_ME)), BigInt(playerKey(other)), BigInt(theirVersion)) % 10n ** 20n).toString().padStart(20, "0");
  return digits.match(/\d{5}/g)!.join(" ");
};

const head = (conversation: ConversationSummary, over: Partial<ChatPageHead> = {}): ChatPageHead => ({
  conversation,
  encryption: {
    mode: conversation.kind === "world" ? "public" : conversation.kind,
    safetyCode: conversation.kind === "private" && conversation.other ? codeWith(conversation.other.address) : null,
    keyChanges: [],
    joinedAt: null,
  },
  pinned: null,
  standing: null,
  awaitsReply: false,
  writeRefusal: null,
  nextSendAt: MOCK_NOW,
  ...over,
});
const ANNOUNCEMENT = { id: 7, author: P[0]!.address, authorName: P[0]!.name, text: "Raid night is Thursday, 20:00 UTC. Officers: please answer the requests within a day. Be kind in the chat.", at: MOCK_NOW - 2 * DAY, editedAt: null };

type ConversationData = Omit<ChatConversationProps, "onBack" | "onSend" | "onAction" | "onAnswer" | "onOpenPlayer" | "onOpenTitle" | "onLoadOlder" | "onRetry" | "onSeeNotice">;
const conversation = (c: Partial<ConversationData> & Pick<ConversationData, "head" | "messages">): ConversationData => ({ now: MOCK_NOW, timeZone: MOCK_TIME_ZONE, hasOlder: false, noticeSeen: true, ...c });

/** A conversation's states (#955). */
export const CHAT_CONVERSATION = {
  /** The World: a link and an address kept as plain text. No deleted message: the page offers no Delete (CHAT-PAGE). */
  world: conversation({ head: head(WORLD), messages: WORLD_MESSAGES, hasOlder: true }),
  /** Replies: each shows the message it answers above its bubble, or that it is deleted, not available or unreadable. */
  replies: conversation({ head: head(WORLD), messages: REPLY_MESSAGES }),
  /** Replying: the field says whom the draft answers, with the cross that drops the reply. */
  replying: conversation({ head: head(WORLD), messages: REPLY_MESSAGES, initialReply: WORLD_MESSAGES[6]!.id, initialDraft: "Just you. I cleared it twice." }),
  /** Below level 2: the World is read, not written. */
  worldLevelLow: conversation({ head: head(WORLD, { writeRefusal: "level-low" }), messages: WORLD_MESSAGES }),
  /** The rate limit: the player just wrote in the World; Send counts down the 5 seconds. */
  rateLimited: conversation({ head: head(WORLD, { nextSendAt: MOCK_NOW + CHAT_WORLD_INTERVAL_S }), messages: [...WORLD_MESSAGES, msg(WORLD_CONVERSATION, ME_AUTHOR, 0, "Good luck in the league today!")], initialDraft: "And one more" }),
  /** The guild: its announcement pinned, the log's joins, promotions, kicks and leaves among the messages. */
  guild: conversation({ head: head(GUILD_SUMMARY, { pinned: ANNOUNCEMENT }), messages: GUILD_MESSAGES }),
  /** The guild with no announcement: its emblem, name and tag above the conversation, the way to its page (CHAT-PAGE). */
  guildUnpinned: conversation({ head: head(GUILD_SUMMARY), messages: GUILD_MESSAGES }),
  /** A private conversation with a friend: no encryption line or notice once it has messages (CHAT-PAGE). */
  private: conversation({ head: head(FRIEND_SUMMARY, { standing: "open" }), messages: PRIVATE_MESSAGES }),
  /** Two-figure levels (#1065): the friend at level 10, in the head and beside their messages, the star holding both figures. */
  twoFigures: conversation({ head: head(FRIEND_10_SUMMARY, { standing: "open" }), messages: PRIVATE_MESSAGES_10 }),
  /** A stranger's request: Accept or Decline; replying accepts it too. */
  request: conversation({ head: head(REQUEST, { standing: "request" }), messages: REQUEST_MESSAGES }),
  /** The player's own request to a stranger, waiting in their Requests. */
  awaitingReply: conversation({ head: head(summary({ id: DM_STRANGER, kind: "private", other: STRANGER }), { standing: "open", awaitsReply: true }), messages: [msg(DM_STRANGER, ME_AUTHOR, 60, "Hello! Fancy a friendly raid?")] }),
  /** A player who blocks the viewer, or declined their request: only "not available". */
  unavailable: conversation({ head: head(summary({ id: DM_STRANGER, kind: "private", other: STRANGER }), { standing: "none", writeRefusal: "blocked" }), messages: [] }),
  /** The report dialog open on a scam. */
  report: conversation({ head: head(WORLD), messages: WORLD_MESSAGES, initialReport: WORLD_MESSAGES[2]!.id }),
  /**
   * An empty conversation, the player's first private one: a friend with no message yet; it opens on what is encrypted, the notice
   * above the field (CHAT-PAGE: both until the first message).
   */
  empty: conversation({ head: head(summary({ id: DM_FRIEND, kind: "private", other: FRIEND }), { standing: "open" }), messages: [], noticeSeen: false }),
  /** A private conversation the read no longer finds (#1025): "not there any more", with Back to the list. */
  gone: conversation({ head: null, messages: [] }),
  loading: conversation({ head: undefined, messages: [] }),
  failed: conversation({ head: undefined, messages: [], error: "The chat did not answer: try again in a moment." }),
  /** End-to-end encryption (#997): the Encryption sheet of a private conversation, with the safety code. */
  encryptionSheet: conversation({ head: head(FRIEND_SUMMARY, { standing: "open" }), messages: PRIVATE_MESSAGES, initialEncryptionOpen: true }),
  /** The friend's security key changed 20 minutes ago: a line among the messages, with "View code"; the code is the new key's. */
  keyChanged: conversation({
    head: head(FRIEND_SUMMARY, { standing: "open", encryption: { mode: "private", safetyCode: codeWith(FRIEND.address, 2), keyChanges: [{ at: MOCK_NOW - 20 * 60, version: 2 }], joinedAt: null } }),
    messages: PRIVATE_MESSAGES,
  }),
  /** Messages this device cannot open (a key it does not hold, or a commitment that does not match), in private. */
  unreadable: conversation({
    head: head(FRIEND_SUMMARY, { standing: "open" }),
    messages: [msg(DM_FRIEND, FRIEND_AUTHOR, DAY + 2 * HOUR, "", { unreadable: true, mayReport: false }), msg(DM_FRIEND, ME_AUTHOR, DAY + HOUR, "", { unreadable: true, mayReport: false }), ...PRIVATE_MESSAGES.slice(2)],
  }),
  /** A member who joined the guild an hour ago: the line that the messages from before are not shown, and the newer ones. */
  guildJoiner: conversation({
    head: head(GUILD_SUMMARY, { pinned: ANNOUNCEMENT, encryption: { mode: "guild", safetyCode: null, keyChanges: [], joinedAt: MOCK_NOW - HOUR } }),
    messages: GUILD_MESSAGES.filter((x) => x.at >= MOCK_NOW - HOUR),
  }),
  /** The report dialog open on a private message: what goes to the moderators, decrypted. */
  reportPrivate: conversation({ head: head(FRIEND_SUMMARY, { standing: "open" }), messages: PRIVATE_MESSAGES, initialReport: PRIVATE_MESSAGES[2]!.id }),
  /** The report dialog open on a guild message: the same warning. */
  reportGuild: conversation({ head: head(GUILD_SUMMARY, { pinned: ANNOUNCEMENT }), messages: GUILD_MESSAGES, initialReport: GUILD_MESSAGES.find((x) => x.kind === "message" && !x.mine)!.id }),
  /** WRAP360 in private: the longest name and address, its key's change, an unreadable message, the sheet open. */
  stressPrivate: conversation({
    head: head(summary({ id: privateConversation(CHAT_ME, LONG_ADDRESS), kind: "private", other: STRESS_PROFILE }), {
      standing: "open",
      encryption: { mode: "private", safetyCode: codeWith(LONG_ADDRESS, 2), keyChanges: [{ at: MOCK_NOW - 2 * DAY, version: 2 }], joinedAt: null },
    }),
    messages: [msg("dm", STRESS_AUTHOR, 3 * DAY, "", { unreadable: true, mayReport: false }), msg("dm", STRESS_AUTHOR, DAY, STRESS_TEXT), msg("dm", ME_AUTHOR, 60, STRESS_TEXT)],
    initialEncryptionOpen: true,
  }),
  /** WRAP360: the longest name and address, the guild's longest tag, a message of 200 characters in one word, a long announcement. */
  stress: conversation({
    head: head({ ...GUILD_SUMMARY, guild: GUILD_BADGE.stress }, { pinned: { ...ANNOUNCEMENT, authorName: LONG_NAME, text: STRESS_TEXT.repeat(3) } }),
    messages: [
      msg(GUILD_ID, STRESS_AUTHOR, 400 * DAY, STRESS_TEXT),
      msg(GUILD_ID, { ...STRESS_AUTHOR, address: STRESS_NONAME.address, name: null }, 3 * DAY, `${LONG_ADDRESS} ${STRESS_TEXT}`.slice(0, CHAT_MESSAGE_MAX)),
      event(GUILD_ID, { kind: "kicked", actor: LONG_ADDRESS, actorName: LONG_NAME, target: STRESS_NONAME.address, targetName: LONG_NAME, reason: LONG_WORD }, DAY),
      msg(GUILD_ID, ME_AUTHOR, 60, STRESS_TEXT, { replyTo: { id: "stress", state: "shown", author: STRESS_AUTHOR, text: STRESS_TEXT, mine: false } }),
    ],
    initialDraft: STRESS_TEXT + "!",
  }),
} satisfies Record<string, ConversationData>;
