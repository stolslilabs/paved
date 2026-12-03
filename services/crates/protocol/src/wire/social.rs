//! The social service's wire (`services.md` sections 5 and 8, `social.md` 5.3 and 5.4): the refusals, the login, the
//! configuration, the World's messages and the socket's frames. The routes of S2 to S5 (#1232 to #1235) add theirs here,
//! under the same generated declaration.

use crate::{Login, Signature, WorldMessage};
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
        InviteExpired,
        // The service's: no or an expired session, a bad signature; the indexer behind the client's block or down;
        // a request that does not parse; a rate limit outside the chat's (follows, invitations).
        Unauthenticated, ChainBehind, ChainUnavailable, Invalid, RateLimited,
    }

    /// Every refusal of the social service (a 4xx or 5xx, and the socket's `error` frame): `code` is stable, `detail`
    /// is for a human and never parsed.
    pub struct SocialError { pub code: ErrorCode, pub detail: String }

    /// `GET /v1/login`: the challenge to sign under `'Paved Social'` on `chain_id`.
    pub struct LoginChallenge {
        #[cfg_attr(feature = "ts", ts(type = "string"))]
        pub chain_id: Felt,
        pub challenge: Login,
    }

    /// `POST /v1/login`: `public_key` only for an account not deployed yet (`social.md` 5.3), checked against the
    /// counterfactual address.
    pub struct LoginRequest {
        #[cfg_attr(feature = "ts", ts(type = "string"))]
        pub account: Felt,
        pub challenge: Login,
        pub signature: Signature,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        #[cfg_attr(feature = "ts", ts(optional, type = "string"))]
        pub public_key: Option<Felt>,
    }

    /// The answer to a login: the bearer token, and its expiry (seconds), renewed while it is used.
    pub struct Session { pub token: String, pub expires_at: u64 }

    /// The lowest guild rank (0 Recruit to 4 Leader) each right needs (game-core's `GUILD_RIGHTS`).
    pub struct GuildRights { pub invite: u8, pub answer: u8, pub post: u8, pub kick: u8, pub promote: u8, pub settings: u8 }

    /// `GET /v1/config`: the figures a client draws with (`services.md` 5); lengths in characters, times in seconds;
    /// a client reloads the word list when `word_list_version` changes.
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
        pub guild_rights: GuildRights,
        pub online_window_s: u32,
        pub word_list_version: u32,
    }

    /// `POST /v1/world`: the signed message, the text whose `string_hash` is its `text_hash`, the signature.
    pub struct WorldPost { pub message: WorldMessage, pub text: String, pub signature: Signature }

    /// A World message as served: `text` filtered, `null` once deleted; `reply_to` the answered message's id.
    pub struct WorldRow {
        pub id: String,
        #[cfg_attr(feature = "ts", ts(type = "string"))]
        pub sender: Felt,
        pub text: Option<String>,
        pub reply_to: Option<String>,
        pub at: u64,
    }

    /// A page of a list, the latest first: `next` is the cursor of the older ones, null at the end.
    pub struct Page<T> { pub items: Vec<T>, pub next: Option<String> }

    /// A frame the client sends on the socket; `auth` first, with the session's token.
    #[serde(tag = "type", rename_all = "kebab-case")]
    pub enum ClientFrame {
        Auth { token: String },
        Subscribe { conversation: String },
        Unsubscribe { conversation: String },
    }

    /// A frame the service sends on the socket.
    #[serde(tag = "type", rename_all = "kebab-case")]
    pub enum ServerFrame {
        Message { conversation: String, message: WorldRow },
        Deleted { conversation: String, id: String },
        Error { error: SocialError },
    }
}
