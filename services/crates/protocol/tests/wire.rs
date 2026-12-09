//! The wire types (#1219): their JSON form, and their TypeScript declaration against the committed
//! `packages/chain/src/wire.ts`. After a change of a wire type, rewrite it with
//! `PAVED_WIRE_WRITE=1 cargo test -p paved-protocol --test wire` and commit it.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::unwrap_used)]

use paved_protocol::wire::{chat::*, guild::*, indexer::*, players::*, social::*};
use paved_protocol::{
    Epoch, Felt, Follow, Invitation, JoinRequest, Login, Message, MessagingKey, Signature, U256, WorldMessage,
};
use serde_json::{Value, json};
use std::path::Path;
use ts_rs::{Config, TS};

/// The declaration of every wire type, in the order written: each with its doc comment, exported.
fn declaration() -> String {
    // Every number on the wire is a safe integer: a 64-bit one is a `number` in TypeScript, never a `bigint`.
    let cfg = Config::new().with_large_int("number");
    let mut out = String::from(
        "// Generated from services/crates/protocol/src/wire (#1219) by its tests/wire.rs: do not edit. After a change of a\n\
         // wire type: PAVED_WIRE_WRITE=1 cargo test -p paved-protocol --test wire (in services/).\n",
    );
    macro_rules! declare {
        ($($ty:ty),* $(,)?) => {
            $(
                out.push('\n');
                out.push_str(&<$ty as TS>::docs().unwrap_or_default());
                out.push_str("export ");
                out.push_str(&<$ty as TS>::decl(&cfg));
                out.push('\n');
            )*
        };
    }
    declare! {
        // The indexer's answers.
        ApiHead, IndexerState, Unavailable, OkStatus, ErrorStatus, GameContract, Envelope, ErrorAnswer,
        UnavailableAnswer, HeadContracts, HeadChecks, HeadAnswer, TournamentSummary, TournamentsAnswer,
        TournamentDetail, DayEconomy, TournamentAnswer, LeaderboardEntry, LeaderboardAnswer, PlayerInfo, PlayerStats,
        UnsettledGame, PlayerAnswer, GameRow, GameEconomy, PlayerGamesAnswer, GameAnswer, EntryAnswer, TaskTarget,
        CobblesKind, QuestDefinition, AchievementDefinition, DefinitionsAnswer, TaskProgress, PlayerQuest,
        PlayerQuestsAnswer, PlayerAchievement, PlayerAchievementsAnswer, PlayerCobblesAnswer, Pack, PacksAnswer,
        PackPurchase, PlayerPacksAnswer, SkinPrice, SkinsAnswer, OwnedSkins, PlayerSkinsAnswer, ReferralTotal,
        PlayerReferralsAnswer, PvpAttack, AttackSide, PlayerAttacksAnswer, PlayerAttackAnswer, CobbleClaimKind,
        CobbleClaim, CreditClaim, PlayerClaimsAnswer, VaultClaimKind, VaultClaim, PlayerVaultClaimsAnswer, NameSource,
        NameHolderAnswer, EstateFounding, InventoryCount, PlayerEstateAnswer,
        PendingChest, OpenChest, PlayerChestsAnswer, ShopPurchase, PlayerShopAnswer, GuildRow, GuildMemberRow, GuildAnswer,
        GuildLogKind, GuildLogRow, GuildLogAnswer, Membership, PlayerGuildAnswer,
        VillageLayout, PlayerVillageAnswer, ArenaAttack, PlayerArenaAttackAnswer, AttackMove, AttackMovesAnswer,
        RankingEntry, RankingPageAnswer, RankingPlaceAnswer, RankingAmongAnswer,
        StructureCategory, StructureRecord, RecordSpan, SeasonRecord, SeasonStanding, PlayerRecordsAnswer,
        GuildListingRow, GuildSearchAnswer, GuildSuggestionsAnswer, GuildRankingAnswer, GuildPlaceAnswer,
        AccountKey, AccountKeysAnswer, TrialGameEnd, TrialGameAnswer, TrialPrize, PlayerTrialPrizesAnswer,
        PuzzleEntry, PuzzlePlace, PuzzleStandingAnswer, PuzzleResultAnswer, PuzzlePrize, PlayerPuzzlePrizesAnswer,
        KnockoutGame, KnockoutStep, KnockoutSeat, KnockoutClaim, KnockoutRun, KnockoutWeekAnswer, KnockoutEntrant,
        KnockoutBracketAnswer, JoustJouster, JoustSettlement, JoustSide, JoustClaim, JoustMe, JoustWeekAnswer,
        JoustRankingEntry, JoustPlace, JoustRankingAnswer, JoustGameAnswer, ExpeditionClaim, ExpeditionOwn,
        ExpeditionWeekAnswer, ExpeditionDraw, ExpeditionMove, ExpeditionBoardAnswer, ExpeditionStandingEntry,
        ExpeditionPlace, ExpeditionStandingAnswer, MasterpieceClaim, MasterpieceBar, MasterpieceEntry, MasterpieceOwn,
        MasterpieceWeekAnswer, MasterpiecePlace, MasterpieceRankingAnswer, MasterpieceDay, MasterpieceOpen, MasterpieceMove,
        MasterpieceBoardAnswer, ColossusTier, ColossusCompletion, ColossusLot, ColossusBuilder, ColossusClaim, ColossusMe,
        ColossusWeekAnswer, ColossusPlace, ColossusBuildersAnswer, ColossusTile, ColossusCell, ColossusBoardAnswer,
        // The social service's.
        // The social service's: its frame, then the signed messages its requests carry, then its routes'.
        ErrorCode, SocialError, LoginChallenge, LoginRequest, Session, GuildRights, SocialConfig, WordList,
        Page<PublicProfile>, ClientFrame, ServerFrame,
        Signature, U256, Login, WorldMessage, Message, Epoch, MessagingKey, JoinRequest, Invitation, Follow,
        PublicProfile, PlayerQuery, PlayerPlace, PlayerRanking, FollowRow, FollowLists, FollowStatus, FollowRequest, TargetRequest, PresenceSetting, ReportReason,
        RevealedMessage, ReportRequest,
        ChatKind, PrivateStanding, ChatAuthor, SealedEnvelope, ChatBody, ChatRow, ConversationSummary, ChatOverview,
        ConversationPage, ChatHead, WorldPost, SealedPost, AnswerRequest, KeyBinding, KeyBindings, Wrap, EpochRecord,
        JoinRequestPost, GuildRequestRow, InvitationPost, InvitationRow, GuildDescription, Announcement, Announcements,
        AnnouncementPost, MyGuild, GuildPage,
    }
    out
}

#[test]
fn the_committed_declaration_is_the_types() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../packages/chain/src/wire.ts");
    let generated = declaration();
    if std::env::var_os("PAVED_WIRE_WRITE").is_some() {
        std::fs::write(&path, &generated).unwrap();
    }
    let committed = std::fs::read_to_string(&path).unwrap_or_default();
    assert!(
        committed == generated,
        "packages/chain/src/wire.ts differs from the Rust wire types: run PAVED_WIRE_WRITE=1 cargo test -p paved-protocol --test wire"
    );
}

fn round_trip<T: serde::Serialize + serde::de::DeserializeOwned + PartialEq + std::fmt::Debug>(value: Value) -> T {
    let parsed: T = serde_json::from_value(value.clone()).unwrap();
    assert_eq!(serde_json::to_value(&parsed).unwrap(), value);
    parsed
}

#[test]
fn an_indexer_answer_is_its_rows_beside_the_envelope() {
    let head = json!({ "number": 12, "hash": "0xab", "timestamp": 1_700_000_000 });
    let answer: NameHolderAnswer = round_trip(json!({
        "version": 1, "status": "ok", "head": head, "behind": 0,
        "name": "Alice", "player_id": null, "source": null,
    }));
    assert_eq!(answer.envelope.head.number, 12);
    // The optional fields of a 503 and of the head's contracts are left out when absent, as the TypeScript indexer does.
    round_trip::<UnavailableAnswer>(json!({ "version": 1, "status": "rewinding", "head": null }));
    round_trip::<HeadContracts>(json!({
        "challenge": "0x1", "account": "0x2", "missions": "0x3", "economy": "0x4", "collection": null, "vault": "0x5",
    }));
    round_trip::<ErrorAnswer>(
        json!({ "version": 1, "status": "error", "error": "bad id", "state": "ok", "head": head }),
    );
    // A task's progress is its target and its count, in one object.
    round_trip::<TaskProgress>(json!({ "task_id": 3, "total": 5, "count": 2 }));
}

#[test]
fn a_refusal_is_its_code_and_a_detail() {
    for (code, text) in [
        (ErrorCode::SelfTarget, "self"),
        (ErrorCode::NotARequest, "not-a-request"),
        (ErrorCode::RankNotAbove, "rank-not-above"),
        (ErrorCode::LeaderMustTransfer, "leader-must-transfer"),
        (ErrorCode::ChainBehind, "chain-behind"),
        (ErrorCode::UnknownPlayer, "unknown-player"),
    ] {
        assert_eq!(serde_json::to_value(code).unwrap(), json!(text));
    }
    round_trip::<SocialError>(json!({ "code": "too-fast", "detail": "wait 3 s", "retry_at": 1_700_000_003 }));
    round_trip::<SocialError>(json!({ "code": "no-key", "detail": "" }));
    let frame: ServerFrame = round_trip(json!({ "type": "error", "error": { "code": "blocked", "detail": "" } }));
    assert!(matches!(frame, ServerFrame::Error { .. }));
    assert!(serde_json::from_value::<ErrorCode>(json!("no-such-code")).is_err());
}

#[test]
fn a_login_carries_the_signed_challenge() {
    let request: LoginRequest = round_trip(json!({
        "account": "0x123",
        "chain_id": "0x534e5f5345504f4c4941",
        "challenge": { "origin": "https://social.example", "nonce": "0x7", "expiry": "1700000300" },
        "signature": { "r": "0x1", "s": "0x2" },
    }));
    assert_eq!(request.public_key, None);
    assert_eq!(
        request.challenge,
        Login {
            origin: "https://social.example".into(),
            nonce: Felt::from(7u8),
            expiry: 1_700_000_300
        }
    );
    assert_eq!(
        request.signature,
        Signature {
            r: Felt::ONE,
            s: Felt::TWO
        }
    );
    let post: WorldPost = round_trip(json!({
        "message": {
            "conversation": "world", "sender": "0x123", "text_hash": "0x9", "reply_to": "0x0", "at": "1700000000",
            "counter": "4",
        },
        "text": "hello", "signature": { "r": "0x1", "s": "0x2" },
    }));
    assert_eq!(
        post.message,
        WorldMessage {
            conversation: "world".into(),
            sender: Felt::from(0x123u16),
            text_hash: Felt::from(9u8),
            reply_to: Felt::ZERO,
            at: 1_700_000_000,
            counter: 4,
        }
    );
    round_trip::<ClientFrame>(json!({ "type": "subscribe", "conversation": "world" }));
    round_trip::<ClientFrame>(json!({ "type": "subscribe", "conversation": null }));
    // A resume names the last sequence number the client holds.
    round_trip::<ClientFrame>(json!({ "type": "subscribe", "conversation": "world", "after": 41 }));
}

fn profile(address: &str) -> Value {
    json!({
        "address": address, "name": "Alice", "look": null, "level": 3, "crowns": 120, "league": 2, "score": 40,
        "last_seen": null,
    })
}

const SIGNATURE: &str = r#"{ "r": "0x1", "s": "0x2" }"#;

fn signature() -> Value {
    serde_json::from_str(SIGNATURE).unwrap()
}

#[test]
fn the_players_routes_carry_profiles_and_targets() {
    let lists: FollowLists = round_trip(json!({
        "friends": [{ "profile": profile("0x1"), "since": 10, "is_new": false }],
        "following": [], "followers": [{ "profile": profile("0x2"), "since": 12, "is_new": true }],
        "new_followers": 1, "blocked": [],
    }));
    assert_eq!(lists.followers[0].profile.last_seen, None);
    round_trip::<Page<PublicProfile>>(json!({ "items": [profile("0x3")], "next": "c2" }));
    round_trip::<TargetRequest>(json!({ "target": "0x3" }));
    let follow: FollowRequest = round_trip(json!({
        "follow": { "follower": "0x1", "followed": "0x3", "at": "1800000000" },
        "signature": { "r": "0x5", "s": "0x6" },
    }));
    assert_eq!(follow.follow.at, 1_800_000_000);
    let report: ReportRequest = round_trip(json!({
        "conversation": "dm:0x1:0x2", "message": "m7", "reason": "scam",
        "revealed": [{ "id": "m7", "text": "send me your key", "franking_key": "0xaa" }],
    }));
    assert_eq!(report.reason, ReportReason::Scam);
}

#[test]
fn a_message_is_a_world_text_or_a_sealed_envelope() {
    let author = json!({ "address": "0x1", "name": null, "look": null, "level": 2, "league": 0, "guild_tag": "#7" });
    let world: ChatRow = round_trip(json!({
        "id": "w1", "conversation": "world", "author": author, "at": 5,
        "body": { "kind": "text", "text": "hi •••", "reply_to": null }, "may_delete": true, "may_report": false,
    }));
    assert!(matches!(world.body, Some(ChatBody::Text { .. })));
    let sealed = json!({
        "message": {
            "conversation": "guild:7", "sender": "0x1", "epoch": "3", "sender_version": "1", "reader_version": "0",
            "at": "5", "counter": "9", "sealed": { "low": "0x1", "high": "0x2" }, "commitment": { "low": "0x3", "high": "0x0" },
        },
        "reply_to": "g4", "nonce": "AAAA", "ciphertext": "BBBB", "signature": signature(),
    });
    let post: SealedPost = round_trip(json!({ "envelope": sealed }));
    assert_eq!(post.envelope.message.epoch, 3);
    let head = json!({
        "conversation": { "id": "world", "kind": "world", "guild": null, "other": null, "last": null, "unread": 0 },
        "standing": null, "awaits_reply": false, "write_refusal": "unauthenticated", "next_send_at": 6,
    });
    let deleted: ServerFrame = round_trip(json!({
        "type": "message",
        "message": { "id": "g5", "conversation": "guild:7", "author": author, "at": 6, "body": null, "may_delete": false, "may_report": false },
        "seq": 8, "head": head,
    }));
    assert!(matches!(deleted, ServerFrame::Message { .. }));
    let gone: ServerFrame =
        round_trip(json!({ "type": "deleted", "conversation": "world", "id": "4", "seq": 9, "head": head }));
    assert!(matches!(gone, ServerFrame::Deleted { seq: 9, .. }));
    round_trip::<ServerFrame>(json!({ "type": "subscribed", "conversation": "world", "seq": 8 }));
    round_trip::<ServerFrame>(json!({ "type": "resync", "conversation": "world" }));
    let record: EpochRecord = round_trip(json!({
        "epoch": {
            "guild": "7", "number": "4", "block": "1200", "members": { "low": "0x1", "high": "0x0" },
            "wraps": { "low": "0x2", "high": "0x0" }, "key_commitment": { "low": "0x3", "high": "0x0" },
            "creator": "0x1", "at": "1700000000",
        },
        "wraps": [{ "member": "0x1", "key_version": "2", "enc": "AAAA", "ciphertext": "BBBB" }],
        "signature": signature(),
    }));
    assert_eq!(record.wraps[0].key_version, 2);
    round_trip::<KeyBindings>(json!({
        "address": "0x1",
        "bindings": [{
            "binding": { "account": "0x1", "public_key": { "low": "0x5", "high": "0x6" }, "key_version": "1", "time": "9" },
            "signature": signature(), "accepted_at": 10,
        }],
    }));
}

#[test]
fn a_guild_request_and_an_invitation_carry_what_the_chain_redeems() {
    let request = json!({ "guild": "0x99", "guild_id": "7", "player": "0x1", "nonce": "0", "expiry": "1700086400" });
    let post: JoinRequestPost =
        round_trip(json!({ "request": request, "message": "let me in", "signature": signature() }));
    assert_eq!(post.request.guild_id, 7);
    let invitation = json!({
        "guild": "0x99", "guild_id": "7", "inviter": "0x2", "invitee": "0x1", "nonce": "3", "expiry": "1700604800",
    });
    let mine: MyGuild = round_trip(json!({
        "request": null,
        "invitations": [{
            "guild": 7, "inviter": profile("0x2"), "invitee": profile("0x1"), "sent_at": 1, "expires_at": 604801,
            "invitation": invitation, "signature": signature(),
        }],
        "unread": 2, "badge": 3,
    }));
    assert_eq!(mine.invitations[0].invitation.nonce, 3);
    round_trip::<Announcements>(json!({
        "announcements": [{ "id": 1, "author": "0x2", "author_name": null, "text": "war at 8", "at": 4, "edited_at": null }],
        "unread": 1,
    }));
    round_trip::<AnswerRequest>(json!({ "accept": false }));
}
