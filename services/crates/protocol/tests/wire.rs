//! The wire types (#1219): their JSON form, and their TypeScript declaration against the committed
//! `packages/chain/src/wire.ts`. After a change of a wire type, rewrite it with
//! `PAVED_WIRE_WRITE=1 cargo test -p paved-protocol --test wire` and commit it.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::unwrap_used)]

use paved_protocol::wire::indexer::*;
use paved_protocol::wire::social::*;
use paved_protocol::{Felt, Login, Signature, WorldMessage};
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
        NameHolderAnswer,
        // The social service's.
        ErrorCode, SocialError, Signature, Login, WorldMessage, LoginChallenge, LoginRequest, Session, GuildRights,
        SocialConfig, WorldPost, WorldRow, Page<WorldRow>, ClientFrame, ServerFrame,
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
    round_trip::<SocialError>(json!({ "code": "too-fast", "detail": "wait 3 s" }));
    let frame: ServerFrame = round_trip(json!({ "type": "error", "error": { "code": "blocked", "detail": "" } }));
    assert!(matches!(frame, ServerFrame::Error { .. }));
    assert!(serde_json::from_value::<ErrorCode>(json!("no-such-code")).is_err());
}

#[test]
fn a_login_carries_the_signed_challenge() {
    let request: LoginRequest = round_trip(json!({
        "account": "0x123",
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
}
