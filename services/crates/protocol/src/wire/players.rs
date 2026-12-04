//! The players' routes (S2, #1232; `SocialSource` and `FollowSource` of `packages/app/src/data/social-source.ts`):
//! profiles, search, follows, friends, blocks, mutes, presence, and reports (S6, #1236). `me` is the session's player.

use crate::{Follow, Signature};

wire! {
    /// A player as anyone sees them: the service's names and presence beside the indexer's chain facts. `look` the
    /// saved avatar (a felt, decimal), `league` 0 Wood to 22 Grand Master; `last_seen` (seconds) is null for a player
    /// who hides their presence (`services.md` 8.1). `GET /v1/players/{address}`.
    pub struct PublicProfile {
        pub address: String,
        pub name: Option<String>,
        pub look: Option<String>,
        pub level: u64,
        pub crowns: u64,
        pub league: u64,
        pub score: u64,
        pub last_seen: Option<u64>,
    }

    /// `GET /v1/players?q=&cursor=`: by name from the start of a word, whatever the case, or the one player of an
    /// address; a `Page<PublicProfile>`. `GET /v1/me/suggestions` and `GET /v1/me/mutes` answer the same page.
    pub struct PlayerQuery { pub q: String, pub cursor: Option<String> }

    /// A player's place in the ranking (1 first, past the list too) and their profile.
    pub struct PlayerPlace { pub place: u64, pub profile: PublicProfile }

    /// `GET /v1/ranking/players`: the first 100 players by crowns, then level, then ID (game-core's `rankPlayers`), and
    /// the session's player's place (`me`, null for a guest).
    pub struct PlayerRanking { pub players: Vec<PublicProfile>, pub me: Option<PlayerPlace> }

    /// A player on a follow list: since when (the follow, the later of a friendship's two, the block); `is_new` a
    /// follower who came after `POST /v1/me/followers/seen`.
    pub struct FollowRow { pub profile: PublicProfile, pub since: u64, pub is_new: bool }

    /// `GET /v1/me/follows`: the player's own lists, online first then the latest seen; `blocked` the latest first.
    pub struct FollowLists {
        pub friends: Vec<FollowRow>,
        pub following: Vec<FollowRow>,
        pub followers: Vec<FollowRow>,
        pub new_followers: u64,
        pub blocked: Vec<FollowRow>,
    }

    /// `GET /v1/players/{address}/follow`: another player as `me` sees them; never says whether they block `me`.
    pub struct FollowStatus {
        pub following: bool,
        pub follows_you: bool,
        pub friend: bool,
        pub blocking: bool,
        pub followers: u64,
        pub followed: u64,
    }

    /// `POST /v1/me/follow`: the follow, signed by the session's player (`follower`) with the session's key.
    pub struct FollowRequest { pub follow: Follow, pub signature: Signature }

    /// The player a write is about: `POST /v1/me/block`, `/unfollow`, `/remove-follower`, `/unblock`,
    /// `/mute` and `/unmute`.
    pub struct TargetRequest { pub target: String }

    /// `PUT /v1/me/presence`, and `GET` the same: a hidden player is served as never online, to everyone.
    pub struct PresenceSetting { pub hidden: bool }

    #[serde(rename_all = "lowercase")]
    pub enum ReportReason { Spam, Scam, Harassment, Other }

    /// A message of an encrypted conversation as its reporter reveals it (`messaging-encryption.md` 8): its text and
    /// its franking key (hexadecimal), checked by the service against the commitment its sender signed.
    pub struct RevealedMessage { pub id: String, pub text: String, pub franking_key: String }

    /// `POST /v1/reports`: a message and why; in a guild's or a private conversation, `revealed` holds it and the 5
    /// before it, opened by the reporter (empty in the World, whose texts the service holds).
    pub struct ReportRequest {
        pub conversation: String,
        pub message: String,
        pub reason: ReportReason,
        pub revealed: Vec<RevealedMessage>,
    }
}
