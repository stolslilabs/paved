//! The follows' rules against game-core's (#1232): every case of `services/fixtures/social-rules.json`'s `follow`
//! section, generated from `follow.ts`'s writes, gets game-core's answer from the store (the same refusal, or allowed
//! with the same change), and leaves the same follows and blocks; then the other writes, the mutes and presence over HTTP.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::collections::BTreeSet;
use std::sync::Arc;
use std::sync::atomic::AtomicU64;

use common::{START, Server, TempFile, refused};
use paved_protocol::Felt;
use paved_protocol::wire::social::ErrorCode;
use paved_social::store::{Store, hex};
use serde_json::{Value, json};

fn felt(value: &Value) -> Felt {
    Felt::from_hex(value.as_str().unwrap()).unwrap()
}

/// Pairs of addresses, in the database's form.
fn pairs(value: &Value) -> BTreeSet<(String, String)> {
    let pair = |p: &Value| (hex(felt(&p[0])), hex(felt(&p[1])));
    value.as_array().unwrap().iter().map(pair).collect()
}

/// The pairs of `table`'s two columns, but `0xa`'s filler follows (to `0x1000` on).
fn held(store: &Store, query: &'static str) -> BTreeSet<(String, String)> {
    let filler = hex(Felt::from(0x1000u32));
    let rows = |db: &rusqlite::Connection| {
        let mut statement = db.prepare(query)?;
        let rows = statement.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    };
    let all: Vec<(String, String)> = store.read(rows).unwrap();
    let me = hex(Felt::from(0xau32));
    all.into_iter().filter(|(a, b)| !(*a == me && *b >= filler)).collect()
}

/// A store holding `graph`: its players (`0xa` to `0xc`, and the filler's), follows and blocks.
fn store_of(file: &TempFile, graph: &Value) -> Store {
    let store = Store::open(&file.0).unwrap();
    let filler = graph["filler"].as_u64().unwrap();
    let players = (0xa..=0xc).chain(0x1000..0x1000 + filler);
    let follows = (0x1000..0x1000 + filler).map(|n| (hex(Felt::from(0xau32)), hex(Felt::from(n))));
    let follows: Vec<_> = follows.chain(pairs(&graph["follows"])).collect();
    let blocks = pairs(&graph["blocks"]);
    store
        .write(|db| {
            let tx = db.transaction()?;
            for n in players {
                tx.execute(
                    "INSERT INTO players (account, since) VALUES (?1, 0)",
                    [hex(Felt::from(n))],
                )?;
            }
            for (a, b) in follows {
                let insert = "INSERT INTO follows VALUES (?1, ?2, 1, '0x1', '0x2')";
                tx.execute(insert, [a, b])?;
            }
            for (a, b) in blocks {
                tx.execute("INSERT INTO blocks VALUES (?1, ?2, 1)", [a, b])?;
            }
            Ok(tx.commit()?)
        })
        .unwrap();
    store
}

#[test]
fn each_follow_write_gets_game_cores_answer_and_leaves_its_graph() {
    let fixture: Value = serde_json::from_str(include_str!("../../../fixtures/social-rules.json")).unwrap();
    let (graphs, cases) = (
        &fixture["follow"]["graphs"],
        fixture["follow"]["cases"].as_array().unwrap(),
    );
    assert_eq!(cases.len(), 160);
    let signature = serde_json::from_value(json!({ "r": "0x1", "s": "0x2" })).unwrap();
    for case in cases {
        let file = TempFile::new("follow-case");
        let store = store_of(&file, &graphs[case["graph"].as_str().unwrap()]);
        let (me, target) = (Felt::from(0xau32), felt(&case["target"]));
        let written = match case["write"].as_str().unwrap() {
            "follow" => store.follow(me, target, START, signature, START),
            "unfollow" => store.unfollow(me, target),
            "remove-follower" => store.unfollow(target, me),
            "block" => store.block(me, target, START),
            "unblock" => store.unblock(me, target),
            other => panic!("no write {other}"),
        }
        .unwrap();
        let (refusal, changed) = match written {
            Ok(changed) => (Value::Null, changed),
            Err(refusal) => (serde_json::to_value(refusal.0.code).unwrap(), false),
        };
        assert_eq!(
            (&refusal, changed),
            (&case["refusal"], case["changed"] == true),
            "{case}"
        );
        let follows = held(&store, "SELECT follower, followed FROM follows");
        let blocks = held(&store, "SELECT blocker, blocked FROM blocks");
        assert_eq!(
            (follows, blocks),
            (pairs(&case["follows"]), pairs(&case["blocks"])),
            "{case}"
        );
    }
}

impl Server {
    fn write(&self, token: &str, route: &str, target: Felt) -> (u16, String) {
        let body = json!({ "target": target.to_hex_string() }).to_string();
        self.send("POST", &format!("/v1/me/{route}"), Some(token), &body)
    }

    fn query<T: rusqlite::types::FromSql + Send + 'static>(&self, query: &'static str) -> T {
        let read = move |db: &rusqlite::Connection| Ok(db.query_row(query, [], |r| r.get(0))?);
        self.runtime
            .block_on(self.social.db(move |store| store.read(read)))
            .unwrap()
    }
}

#[test]
fn the_other_writes_answer_204_and_a_mute_hides_an_author_from_the_world() {
    let file = TempFile::new("writes");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (a, b) = (Felt::from(0xa11ceu32), Felt::from(0xb0bu32));
    let (alice, bob) = (server.session(a, Felt::ONE), server.session(b, Felt::TWO));
    let signature = serde_json::from_value(json!({ "r": "0x1", "s": "0x2" })).unwrap();
    let both = move |store: &Store| {
        let follow = |x, y| store.follow(x, y, START, signature, START);
        Ok((follow(a, b)?, follow(b, a)?))
    };
    assert_eq!(
        server.runtime.block_on(server.social.db(both)).unwrap(),
        (Ok(true), Ok(true))
    );

    // Each write, and again (a no-op): 204 both times; the follows end, the block goes, the mute stays until undone.
    for route in [
        "unfollow",
        "remove-follower",
        "block",
        "unblock",
        "mute",
        "unmute",
        "mute",
    ] {
        assert_eq!([0; 2].map(|_| server.write(&alice, route, b).0), [204; 2], "{route}");
    }
    assert_eq!(server.query::<u32>("SELECT count(*) FROM follows"), 0);
    assert_eq!(server.query::<u32>("SELECT count(*) FROM blocks"), 0);
    assert_eq!(refused(server.write(&alice, "mute", a)), (422, ErrorCode::SelfTarget));
    assert_eq!(server.write(&alice, "unfollow", Felt::ZERO).0, 204);
    let not_a_target = server.send("POST", "/v1/me/unblock", Some(&alice), r#"{"target":"12"}"#);
    assert_eq!(refused(not_a_target), (400, ErrorCode::Invalid));
    assert_eq!(server.request("POST", "/v1/me/followers/seen", Some(&alice)).0, 204);
    assert_eq!(
        server.query::<i64>("SELECT max(followers_seen_at) FROM players"),
        START as i64
    );

    // Bob's World message is hidden from Alice while she mutes him, then while she blocks him; others still see it.
    let rows = |me: &str| {
        let (_, page) = server.request("GET", "/v1/conversations/world", Some(me));
        serde_json::from_str::<Value>(&page).unwrap()["messages"]
            .as_array()
            .unwrap()
            .len()
    };
    let insert = "INSERT INTO messages (conversation, author, author_level, at, text, signed_at, counter, repeat_key) \
        VALUES ('world', ?1, 2, 1, 'hi', 1, '1', zeroblob(32))";
    let author = hex(b);
    server
        .runtime
        .block_on(
            server
                .social
                .db(move |store| store.write(|db| Ok(db.execute(insert, [author])?))),
        )
        .unwrap();
    assert_eq!((rows(&alice), rows(&bob)), (0, 1));
    assert_eq!(server.write(&alice, "unmute", b).0, 204);
    assert_eq!(rows(&alice), 1);
    assert_eq!(server.write(&alice, "block", b).0, 204);
    assert_eq!((rows(&alice), rows(&bob)), (0, 1));
}

#[test]
fn presence_is_written_once_a_minute_hidden_on_request_and_never_across_a_block() {
    let file = TempFile::new("presence");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (a, b, c) = (Felt::from(0xa11ceu32), Felt::from(0xb0bu32), Felt::from(0xcu32));
    let alice = server.session(a, Felt::ONE);
    let bob = server.session(b, Felt::TWO);
    let seen = |viewer: Option<Felt>| {
        let read = move |store: &Store| store.last_seen(viewer, a);
        server.runtime.block_on(server.social.db(read)).unwrap()
    };
    assert_eq!(seen(Some(b)), None, "a session alone is not activity");

    // A request is: written, then not again within the minute (even after a restart), then a minute on.
    let presence = |token: &str| server.request("GET", "/v1/me/presence", Some(token));
    assert_eq!(presence(&alice), (200, r#"{"hidden":false}"#.into()));
    assert_eq!((seen(Some(b)), seen(None)), (Some(START), Some(START)));
    server.at(START + 59);
    presence(&alice);
    assert_eq!(seen(Some(b)), Some(START));
    let again = Server::start(&file, Arc::new(AtomicU64::new(START + 59)));
    again.request("GET", "/v1/me/presence", Some(&alice));
    assert_eq!(seen(Some(b)), Some(START));
    server.at(START + 60);
    presence(&alice);
    assert_eq!(seen(Some(b)), Some(START + 60));

    // Hidden: served to no one, the setting kept; a block either way hides it from the other only.
    let put = |hidden: bool| {
        server.send(
            "PUT",
            "/v1/me/presence",
            Some(&alice),
            &json!({ "hidden": hidden }).to_string(),
        )
    };
    assert_eq!(put(true).0, 204);
    assert_eq!(presence(&alice), (200, r#"{"hidden":true}"#.into()));
    assert_eq!((seen(Some(b)), seen(None), seen(Some(a))), (None, None, None));
    assert_eq!(put(false).0, 204);
    assert_eq!(server.write(&bob, "block", a).0, 204);
    assert_eq!((seen(Some(b)), seen(Some(c))), (None, Some(START + 60)));
    assert_eq!(server.write(&bob, "unblock", a).0, 204);
    assert_eq!(server.write(&alice, "block", b).0, 204);
    assert_eq!((seen(Some(b)), seen(Some(c))), (None, Some(START + 60)));
    assert_eq!(
        refused(server.send("PUT", "/v1/me/presence", Some(&alice), "{}")),
        (400, ErrorCode::Invalid)
    );
}
