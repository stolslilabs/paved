//! The guilds' social routes (S5, #1235; `social.md` 5.2 and 6.3; the off-chain part of `GuildSource`): the signed join
//! requests and invitations held until redeemed on chain, the description and the announcements. The guild itself, its
//! members, ranks and log are the chain's, served by the indexer (I8, #1230); its creation and settings are transactions.

use super::indexer::GuildAnswer;
use super::players::PublicProfile;
use crate::{Invitation, JoinRequest, Signature, WorldMessage};

wire! {
    /// `POST /v1/guilds/{id}/requests`: the player's signed request and its message; one pending at a time,
    /// `POST /v1/me/request/cancel` withdraws it.
    pub struct JoinRequestPost { pub request: JoinRequest, pub message: String, pub signature: Signature }

    /// A pending request as the ranks that answer it see it (`GET /v1/guilds/{id}/requests`, a `Page`), and as its
    /// player does: the signed request an officer redeems with `Guild.accept_request`.
    pub struct GuildRequestRow {
        pub applicant: PublicProfile,
        pub message: String,
        pub sent_at: u64,
        pub request: JoinRequest,
        pub signature: Signature,
    }

    /// `POST /v1/guilds/{id}/invitations`: an officer's or the leader's signed invitation.
    pub struct InvitationPost { pub invitation: Invitation, pub signature: Signature }

    /// An open invitation: what its invitee redeems with `Guild.accept_invitation` (`GET /v1/me/invitations`), and
    /// what the guild sent (`GET /v1/guilds/{id}/invitations`, the ranks that invite), each a `Page`.
    pub struct InvitationRow {
        pub guild: u64,
        pub inviter: PublicProfile,
        pub invitee: PublicProfile,
        pub sent_at: u64,
        pub expires_at: u64,
        pub invitation: Invitation,
        pub signature: Signature,
    }

    /// `GET /v1/guilds/{id}/description`; `PUT` writes it with an `AnnouncementPost` (the ranks with the settings'
    /// right).
    pub struct GuildDescription { pub text: String, pub edited_at: Option<u64> }

    /// An announcement, plain text, pinned at the top of the guild's page; `author_name` as when posted.
    pub struct Announcement {
        pub id: u64,
        pub author: String,
        pub author_name: Option<String>,
        pub text: String,
        pub at: u64,
        pub edited_at: Option<u64>,
    }

    /// `GET /v1/guilds/{id}/announcements`: the latest 20, newest first, for its members; `unread` `me`'s, until
    /// `POST /v1/guilds/{id}/announcements/read`.
    pub struct Announcements { pub announcements: Vec<Announcement>, pub unread: u64 }

    /// A guild text signed by its author (`social.md` 6.3): `POST /v1/guilds/{id}/announcements`, answered with the
    /// `Announcement`, `PUT .../{n}` an edit by its author or the Leader, `POST .../{n}/delete` a deletion (`text` ""),
    /// and `PUT /v1/guilds/{id}/description`. `message` is a `WorldMessage` whose `conversation` is
    /// `guild:<id>:announcements` (`guild:<id>:description` for the description), `sender` the author, `text_hash`
    /// the `string_hash` of `text`, `reply_to` the announcement's id for an edit or a deletion (0 otherwise), `at`
    /// within 5 minutes of the service's clock, and `counter` rising for each author and guild. The service keeps the
    /// text as signed: an announcement is trimmed before it is signed (spaces around it are refused).
    pub struct AnnouncementPost { pub text: String, pub message: WorldMessage, pub signature: Signature }

    /// `GET /v1/me/guild`: `me`'s guild state on the service's side: the pending request, the open invitations newest
    /// first, the unread announcements, and the Guild tab's badge (for the ranks that answer, the requests too).
    pub struct MyGuild {
        pub request: Option<GuildRequestRow>,
        pub invitations: Vec<InvitationRow>,
        pub unread: u64,
        pub badge: u64,
    }

    /// `GET /v1/guilds/{id}` of the social service: the joined read of a guild's page, the client's one call. The
    /// indexer's `GuildAnswer` as it served it (its envelope, the card, the members), then the service's parts as the
    /// bearer (if any) may see them: the description; the announcements, for its members; the invitations sent, for
    /// the ranks that invite; the pending requests, for the ranks that answer them; and `badge`, the viewer's Guild tab
    /// badge as `MyGuild`'s when the page is their guild's (0 otherwise).
    pub struct GuildPage {
        #[serde(flatten)] pub guild: GuildAnswer,
        pub description: GuildDescription,
        pub announcements: Option<Announcements>,
        pub invitations: Option<Vec<InvitationRow>>,
        pub requests: Option<Vec<GuildRequestRow>>,
        pub badge: u64,
    }
}
