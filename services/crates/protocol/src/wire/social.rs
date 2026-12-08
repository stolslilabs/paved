//! The social service's frame (`services.md` sections 5 and 8, `social.md` 5.3): the refusals, the login, the
//! configuration, the lists' pages and the socket's frames. Its routes' requests and answers are `players` (S2),
//! `chat` (S3, S4) and `guild` (S5). A write the service accepts answers 204 unless its route names an answer; a request
//! after the login carries the session's token as a bearer header. Addresses in answers are `0x` and 64 hex digits.

use super::chat::{ChatHead, ChatRow};
use crate::{DataDeletion, Login, Signature};
use starknet_types_core::felt::Felt;

wire! {
    /// A refusal's stable code (`services.md` 5): game-core's refusals (`ChatRefusal`, `FollowRefusal`, `BlockRefusal`,
    /// `GuildRefusal`, the sources' `unknown-player`), then the service's own. A code is never renamed, only added.
    #[serde(rename_all = "kebab-case")]
    pub enum ErrorCode {
        // Chat (game-core's `chat.ts`).
        Empty, TooLong, LevelLow, TooFast, PerMinute, Repeat, NotInGuild, NotYours, Blocking, Blocked, Declined,
        NotAuthor, RankNotAbove, Deleted, #[serde(rename = "self")] SelfTarget, ReportedAlready, Reason, NotARequest,
        NotFound,
        // Follows (`follow.ts`), and an address no player has.
        Limit, UnknownPlayer,
        // Guilds (`guild.ts`).
        InGuild, MemberAlready, NameLength, NameChars, NameTaken, DescriptionLength, Emblem, JoinType, Requirements,
        Full, CrownsLow, Open, ByRequest, InviteOnly, RequestPending, NoRequest, MessageLength, Rank, KickCooldown,
        ReasonLength, TopRank, BottomRank, LeaderMustTransfer, AnnouncementEmpty, AnnouncementLength, InvitedAlready,
        InviteExpired, CreateTooSoon,
        // The service's: no or an expired session, a bad signature; the indexer behind the client's block or down;
        // a request that does not parse; a rate limit outside the chat's (follows, invitations); a private message to a
        // player with no messaging key (`messaging-encryption.md` 5); an epoch another client published first (6.2); a
        // guild message or epoch made before the guild's last membership or key change, past the grace (6.3).
        Unauthenticated, ChainBehind, ChainUnavailable, Invalid, RateLimited, NoKey, EpochTaken, EpochStale,
        // The service failed (its database): nothing about the request, try again later (S1, #1231).
        Internal,
        // The login's (S1, #1231): a challenge past its expiry, one used already or never given, one naming another
        // origin or signed for another chain, a signature the account (or the key sent) does not make.
        ChallengeExpired, ChallengeUnknown, WrongOrigin, WrongChain, BadSignature,
        // A moderator's (S6, #1236): an address banned from the service (its login refused), an account muted in the
        // World (its messages there refused); `retry_at` is the end, absent for a ban with none.
        Banned, Muted,
    }

    /// Every refusal of the social service (a 4xx or 5xx, and the socket's `error` frame): `code` is stable, `detail`
    /// is for a human and never parsed; `retry_at` (seconds) when a rate limit lets the player try again, or when their ban
    /// or World mute ends.
    pub struct SocialError {
        pub code: ErrorCode,
        pub detail: String,
        #[serde(default, skip_serializing_if = "Option::is_none")] #[cfg_attr(feature = "ts", ts(optional))]
        pub retry_at: Option<u64>,
    }

    /// `POST /v1/session/challenge`: the challenge to sign under `'Paved Social'` on `chain_id`, once, before its expiry.
    pub struct LoginChallenge {
        #[cfg_attr(feature = "ts", ts(type = "string"))]
        pub chain_id: Felt,
        pub challenge: Login,
    }

    /// `POST /v1/session`, answered with a `Session`: `chain_id` the chain the client signed for; `public_key` only for an
    /// account not deployed yet (`social.md` 5.3), checked against the counterfactual address.
    pub struct LoginRequest {
        #[cfg_attr(feature = "ts", ts(type = "string"))]
        pub account: Felt,
        #[cfg_attr(feature = "ts", ts(type = "string"))]
        pub chain_id: Felt,
        pub challenge: Login,
        pub signature: Signature,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        #[cfg_attr(feature = "ts", ts(optional, type = "string"))]
        pub public_key: Option<Felt>,
    }

    /// A player's request that the service delete their data (`social.md` 5.2, #1236): the file the host's operator runs
    /// with `paved-services admin delete-account`, not a route. `chain_id` the chain signed for; `public_key` only for an
    /// account not deployed yet, as `LoginRequest`'s.
    pub struct DeletionRequest {
        #[cfg_attr(feature = "ts", ts(type = "string"))]
        pub chain_id: Felt,
        pub deletion: DataDeletion,
        pub signature: Signature,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        #[cfg_attr(feature = "ts", ts(optional, type = "string"))]
        pub public_key: Option<Felt>,
    }

    /// The bearer token, and its expiry (seconds), renewed while it is used. `POST /v1/logout` ends it.
    pub struct Session { pub token: String, pub expires_at: u64 }

    /// The lowest guild rank (0 Recruit to 4 Leader) each right needs (game-core's `GUILD_RIGHTS`).
    pub struct GuildRights { pub invite: u8, pub answer: u8, pub post: u8, pub kick: u8, pub promote: u8, pub settings: u8 }

    /// `GET /v1/config`: the figures a client draws with (`services.md` 5); lengths in characters, times in seconds;
    /// a client reloads the word list (`GET /v1/words`) when `word_list_version` changes.
    pub struct SocialConfig {
        pub chat_message_max: u32,
        pub chat_world_min_level: u32,
        pub chat_world_interval_s: u32,
        pub chat_world_per_minute: u32,
        pub chat_interval_s: u32,
        pub chat_page_size: u32,
        pub follow_limit: u32,
        pub guild_max_members: u32,
        pub guild_name_min: u32,
        pub guild_name_max: u32,
        pub guild_description_max: u32,
        pub guild_announcement_max: u32,
        pub guild_request_message_max: u32,
        pub guild_kick_reason_max: u32,
        pub guild_kick_cooldown_s: u32,
        pub guild_invite_ttl_s: u32,
        pub guild_rights: GuildRights,
        pub online_window_s: u32,
        pub word_list_version: u32,
        /// How long the service keeps a conversation's messages (`social.md` 5.2): the World's, a guild's, a private one's.
        pub chat_retention_world_s: u32,
        pub chat_retention_guild_s: u32,
        pub chat_retention_private_s: u32,
    }

    /// `GET /v1/words`: the word list the World's filter and the readers' clients apply, with its version.
    pub struct WordList { pub version: u32, pub words: Vec<String> }

    /// A page of a list: `next` is the cursor of the following page (`?cursor=`), null at the end.
    pub struct Page<T> { pub items: Vec<T>, pub next: Option<String> }

    /// A frame the client sends on the socket (`GET /v1/socket`): `auth` first, with the session's token (a socket whose
    /// first frame is another reads the World only, as a guest); then the conversations it follows, `null` for every
    /// conversation of the player (the overview's badge). `after`: the last `seq` the client holds of that conversation,
    /// to be sent what came since (a resume); absent, only what comes from now on.
    #[serde(tag = "type", rename_all = "kebab-case")]
    pub enum ClientFrame {
        Auth { token: String },
        Subscribe {
            conversation: Option<String>,
            #[serde(default, skip_serializing_if = "Option::is_none")]
            #[cfg_attr(feature = "ts", ts(optional))]
            after: Option<u64>,
        },
        Unsubscribe { conversation: Option<String> },
    }

    /// A frame the service sends on the socket: a subscription taken, from `seq` on; a new message, one deleted (each
    /// with its conversation's `seq`, one higher than the last, and the conversation's head after it, as `me` sees it);
    /// `resync` when a resume's gap is too large (read the latest page over HTTP, then subscribe again); a new guild
    /// epoch, or a refusal.
    #[serde(tag = "type", rename_all = "kebab-case")]
    pub enum ServerFrame {
        Subscribed { conversation: String, seq: u64 },
        Message { message: Box<ChatRow>, seq: u64, head: Box<ChatHead> },
        Deleted { conversation: String, id: String, seq: u64, head: Box<ChatHead> },
        Resync { conversation: String },
        Epoch { guild: u64, number: u64 },
        Error { error: SocialError },
    }
}
