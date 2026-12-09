//! The messages' routes (S3 and S4, #1233 and #1234; `ChatSource` of `social-source.ts`, `messaging-encryption.md`
//! sections 3 to 7). A conversation's id is `world`, `guild:<id>` or `dm:<a>:<b>` (game-core's `ConversationId`). The
//! World's texts are the service's, filtered; a guild's and a private conversation's are sealed envelopes it cannot read.
//! Bytes (a nonce, a ciphertext, a wrap) are standard base64.

use super::players::PublicProfile;
use super::social::ErrorCode;
use crate::{Epoch, Message, MessagingKey, Signature, WorldMessage};

wire! {
    #[serde(rename_all = "lowercase")]
    pub enum ChatKind { World, Guild, Private }

    /// A private conversation's standing for `me` (game-core's `PrivateStanding`).
    #[serde(rename_all = "lowercase")]
    pub enum PrivateStanding { Open, Request, Declined, None }

    /// A message's author as a conversation shows them; `guild_tag` null in no guild.
    pub struct ChatAuthor {
        pub address: String,
        pub name: Option<String>,
        pub look: Option<String>,
        pub level: u64,
        pub league: u64,
        pub guild_tag: Option<String>,
    }

    /// A sealed message (`messaging-encryption.md` 5 and 6.5): the signed `Message` (its `sealed` the SHA-256 of the
    /// nonce and the ciphertext), the answered message's id in clear, 24 bytes of nonce and 1,040 of ciphertext.
    pub struct SealedEnvelope {
        pub message: Message,
        pub reply_to: Option<String>,
        pub nonce: String,
        pub ciphertext: String,
        pub signature: Signature,
    }

    /// What a message holds: the World's filtered text, or a sealed envelope its readers open.
    #[serde(tag = "kind", rename_all = "lowercase")]
    pub enum ChatBody {
        Text { text: String, reply_to: Option<String> },
        Sealed { envelope: Box<SealedEnvelope> },
    }

    /// One message as `me` is served it, oldest first in a page: `body` null once deleted; `may_delete` and
    /// `may_report` by the service's rules for `me`.
    pub struct ChatRow {
        pub id: String,
        pub conversation: String,
        pub author: ChatAuthor,
        pub at: u64,
        pub body: Option<ChatBody>,
        pub may_delete: bool,
        pub may_report: bool,
    }

    /// A conversation as the Chat tab lists it: its guild's id, or the other player of a private one.
    pub struct ConversationSummary {
        pub id: String,
        pub kind: ChatKind,
        pub guild: Option<u64>,
        pub other: Option<PublicProfile>,
        pub last: Option<ChatRow>,
        pub unread: u64,
    }

    /// `GET /v1/chat`: the World, the guild's, the open private conversations by their last message; the strangers'
    /// requests, the latest first; the badge; whether `me` saw the encryption notice (`POST /v1/me/notice-seen`).
    pub struct ChatOverview {
        pub conversations: Vec<ConversationSummary>,
        pub requests: Vec<ConversationSummary>,
        pub badge: u64,
        pub notice_seen: bool,
    }

    /// `GET /v1/conversations/{id}?before=`: the latest `chat_page_size` messages before the cursor, oldest first;
    /// `before` the older page's cursor. `write_refusal` why `me` may not write here at all; `next_send_at` (seconds)
    /// when the rate limits let `me` write. A conversation `me` may not read is `not-found`.
    pub struct ConversationPage {
        pub conversation: ConversationSummary,
        pub messages: Vec<ChatRow>,
        pub before: Option<String>,
        pub standing: Option<PrivateStanding>,
        pub awaits_reply: bool,
        pub write_refusal: Option<ErrorCode>,
        pub next_send_at: u64,
    }

    /// A conversation's head as a page gives it, without its messages (`ChatPageHead`): what a socket's event carries,
    /// as the conversation stands after it.
    pub struct ChatHead {
        pub conversation: ConversationSummary,
        pub standing: Option<PrivateStanding>,
        pub awaits_reply: bool,
        pub write_refusal: Option<ErrorCode>,
        pub next_send_at: u64,
    }

    /// `POST /v1/conversations/world`, answered with the `ChatRow` kept: the signed message, the text whose
    /// `string_hash` is its `text_hash`, the signature.
    pub struct WorldPost { pub message: WorldMessage, pub text: String, pub signature: Signature }

    /// `POST /v1/conversations/{id}` for a guild's or a private conversation, answered with the `ChatRow` kept; a
    /// first message to a stranger becomes their request.
    pub struct SealedPost { pub envelope: SealedEnvelope }

    /// `POST /v1/conversations/{id}/answer`, a private request's; `POST /v1/guilds/{id}/requests/{player}/answer`
    /// and `POST /v1/me/invitations/{guild}/answer`, a guild's.
    pub struct AnswerRequest { pub accept: bool }

    /// A messaging key bound to its account (`messaging-encryption.md` 3.1); `POST /v1/keys` publishes one,
    /// `accepted_at` (seconds) is the service's when served.
    pub struct KeyBinding { pub binding: MessagingKey, pub signature: Signature, pub accepted_at: Option<u64> }

    /// `GET /v1/keys/{address}`: the account's bindings, the latest version last.
    pub struct KeyBindings { pub address: String, pub bindings: Vec<KeyBinding> }

    /// An epoch key wrapped for one member's messaging key version (`messaging-encryption.md` 2.3): HPKE's `enc` and
    /// ciphertext.
    pub struct Wrap {
        pub member: String,
        #[cfg_attr(feature = "ts", ts(type = "string"))]
        #[serde(with = "crate::snip12::decimal")]
        pub key_version: u128,
        pub enc: String,
        pub ciphertext: String,
    }

    /// `POST /v1/guilds/{id}/epochs` (refused `epoch-taken` when another came first), and each item of
    /// `GET /v1/guilds/{id}/epochs?from=`, a `Page<EpochRecord>`: the signed epoch, its wraps in the members' order.
    pub struct EpochRecord { pub epoch: Epoch, pub wraps: Vec<Wrap>, pub signature: Signature }
}
