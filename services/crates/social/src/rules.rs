//! The figures of the social rules (`services.md` 5): the service enforces these constants and serves them in
//! `GET /v1/config`, so a client draws with what the service will check. Their values are game-core's (`social/chat.ts`,
//! `follow.ts`, `guild.ts`, `presence.ts`); `services/fixtures/social-rules.json`, generated from game-core's constants
//! and refusal functions, is compared with `config()` by the tests, so the two cannot drift.

use paved_protocol::wire::social::{GuildRights, SocialConfig};

// Chat (`chat.ts`).
pub const CHAT_MESSAGE_MAX: u32 = 200;
pub const CHAT_WORLD_MIN_LEVEL: u32 = 2;
pub const CHAT_WORLD_INTERVAL_S: u32 = 5;
pub const CHAT_WORLD_PER_MINUTE: u32 = 10;
pub const CHAT_INTERVAL_S: u32 = 2;
pub const CHAT_PAGE_SIZE: u32 = 50;

// Follows (`follow.ts`).
pub const FOLLOW_LIMIT: u32 = 500;
/// The follows a player may ask a minute (`social.md` 5.3, #954).
pub const FOLLOWS_PER_MINUTE: u32 = 30;
/// A signed follow's time is within this of the service's clock (seconds).
pub const FOLLOW_SKEW_S: u64 = 300;

// Guilds (`guild.ts`); ranks 0 Recruit, 1 Member, 2 Veteran, 3 Officer, 4 Leader.
pub const GUILD_MAX_MEMBERS: u32 = 50;
pub const GUILD_NAME_MIN: u32 = 3;
pub const GUILD_NAME_MAX: u32 = 20;
pub const GUILD_DESCRIPTION_MAX: u32 = 150;
pub const GUILD_ANNOUNCEMENT_MAX: u32 = 500;
pub const GUILD_REQUEST_MESSAGE_MAX: u32 = 100;
pub const GUILD_KICK_REASON_MAX: u32 = 100;
pub const GUILD_KICK_COOLDOWN_S: u32 = 20 * 60;
pub const GUILD_INVITE_TTL_S: u32 = 7 * 86_400;
pub const GUILD_RIGHTS: GuildRights = GuildRights {
    invite: 1,
    answer: 2,
    post: 2,
    kick: 3,
    promote: 3,
    settings: 4,
};

// Presence (`presence.ts`).
pub const ONLINE_WINDOW_S: u32 = 300;
/// A player's `last_seen` is written at most this often (`services.md` 8.1).
pub const PRESENCE_WRITE_EVERY_S: u64 = 60;

// Retention (`social.md` 5.2, game-core's `CHAT_RETENTION_S`): the World 7 days, a guild 90 days, a private conversation
// a year.
pub const CHAT_RETENTION_WORLD_S: u32 = 7 * 86_400;
pub const CHAT_RETENTION_GUILD_S: u32 = 90 * 86_400;
pub const CHAT_RETENTION_PRIVATE_S: u32 = 365 * 86_400;

/// A guild's messages sealed under its latest epoch are still taken this long (seconds) after a membership or key change
/// makes it stale, until the next epoch (#1234's open point 1: messages in flight at a change).
pub const EPOCH_GRACE_S: u64 = 60;

/// The session's length, renewed while it is used (`social.md` 5.3: a day).
pub const SESSION_TTL_S: u64 = 86_400;
/// A session used is renewed at most this often (one write and one read of the account's key on the chain per active
/// player each 10 minutes, not one per request): a rotated key ends the sessions within that time of their next use.
pub const SESSION_RENEW_EVERY_S: u64 = 600;
/// A login's challenge is signed within this time (`social.md` 5.3: 5 minutes).
pub const CHALLENGE_TTL_S: u64 = 300;

/// `GET /v1/config`'s answer, with the served word list's version (`WorldSetup::version`).
pub fn config(word_list_version: u32) -> SocialConfig {
    SocialConfig {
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
        guild_rights: GUILD_RIGHTS,
        online_window_s: ONLINE_WINDOW_S,
        word_list_version,
        chat_retention_world_s: CHAT_RETENTION_WORLD_S,
        chat_retention_guild_s: CHAT_RETENTION_GUILD_S,
        chat_retention_private_s: CHAT_RETENTION_PRIVATE_S,
    }
}
