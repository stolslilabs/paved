//! Deletion on request (#1236 part 2; `social.md` 5.2): a request is taken only signed by its account, for this chain,
//! within its 30 days; the deletion removes the player's data, so that a search of the whole database for their address
//! finds only the moderation log and, as signed, the other player's side of their private conversations with her key
//! (the default decision on #1236 while the owner's answer is pending); her messages read "Message deleted", the other
//! player still opens his, and a ban in force still holds.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::AtomicU64;

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use common::{START, Server, TempFile, Writer, chain_id, conversation, publish, refused, seal};
use paved_protocol::e2e::{self, Header, KeyPair, Scope, Sealed};
use paved_protocol::wire::chat::{ChatBody, ConversationPage, SealedPost};
use paved_protocol::wire::social::{DeletionRequest, ErrorCode};
use paved_protocol::{DataDeletion, Felt, TypedMessage};
use paved_social::deletion::{self, DELETED_AUTHOR, REQUEST_VALID_S};
use paved_social::moderation::{BAN, MUTE, Moderator, sealed_account};
use paved_social::store::{Store, hex};
use rusqlite::params;
use serde_json::{Value, json};

/// `who`'s request, signed by `signer` at `at` for `chain`.
fn request(who: &Writer, signer: &Writer, at: u64, chain: Felt) -> DeletionRequest {
    let deletion = DataDeletion {
        account: who.account,
        at,
    };
    DeletionRequest {
        chain_id: chain,
        signature: signer.sign(deletion.message_hash(chain, who.account)),
        deletion,
        public_key: None,
    }
}

/// Every table and column of the file whose text holds `needle` (any case), as `table.column`.
fn search(store: &Store, needle: &str) -> Vec<String> {
    store
        .read(|db| {
            let mut tables = db.prepare("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")?;
            let tables: Vec<String> = tables.query_map([], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?;
            let mut found = Vec::new();
            for table in tables {
                let mut columns = db.prepare(&format!("SELECT name FROM pragma_table_info('{table}')"))?;
                let columns: Vec<String> = columns.query_map([], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?;
                for column in columns {
                    let query = format!(
                        "SELECT count(*) FROM \"{table}\" WHERE CAST(\"{column}\" AS TEXT) LIKE '%' || ?1 || '%'"
                    );
                    if db.query_row(&query, [needle], |r| r.get::<_, i64>(0))? > 0 {
                        found.push(format!("{table}.{column}"));
                    }
                }
            }
            Ok(found)
        })
        .unwrap()
}

fn page(server: &Server, me: &Writer, path: &str) -> (u16, String) {
    server.request("GET", path, Some(&me.token))
}

#[test]
fn a_request_is_taken_only_signed_by_its_account_for_this_chain_within_its_days() {
    let file = TempFile::new("deletion-request");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (alice, bob) = (Writer::new(&server, 0, 5), Writer::new(&server, 1, 5));
    server.chain.0.lock().unwrap().insert(alice.account, alice.key);
    let check = |request: &DeletionRequest, now: u64| {
        server
            .runtime
            .block_on(deletion::verify(&*server.chain, chain_id(), request, now))
    };
    let now = START + 1_000;
    assert_eq!(check(&request(&alice, &alice, now, chain_id()), now), Ok(alice.account));
    assert_eq!(
        check(&request(&alice, &alice, now - REQUEST_VALID_S, chain_id()), now),
        Ok(alice.account)
    );
    assert!(
        check(&request(&alice, &alice, now - REQUEST_VALID_S - 1, chain_id()), now).is_err(),
        "too old"
    );
    assert!(
        check(&request(&alice, &alice, now + 301, chain_id()), now).is_err(),
        "ahead"
    );
    assert!(
        check(&request(&alice, &alice, now, Felt::from(7u8)), now).is_err(),
        "another chain"
    );
    assert!(
        check(&request(&alice, &bob, now, chain_id()), now).is_err(),
        "another's signature"
    );
    let mut moved = request(&alice, &alice, now, chain_id());
    moved.deletion.account = bob.account;
    assert!(check(&moved, now).is_err(), "signed for another account");

    // An account not deployed yet sends its key, which must make its address.
    server.chain.0.lock().unwrap().clear();
    let mut undeployed = request(&alice, &alice, now, chain_id());
    assert!(check(&undeployed, now).is_err(), "no key");
    undeployed.public_key = Some(bob.key);
    assert!(check(&undeployed, now).is_err(), "another key");
    undeployed.public_key = Some(alice.key);
    assert_eq!(check(&undeployed, now), Ok(alice.account));
}

#[test]
fn a_deletion_leaves_the_address_only_where_it_says_and_the_others_data_whole() {
    let file = TempFile::new("deletion");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let (mut alice, mut bob) = (Writer::new(&server, 0, 5), Writer::new(&server, 1, 5));
    let (ka, kb) = (
        KeyPair::labelled("alice", 1).unwrap(),
        KeyPair::labelled("bob", 1).unwrap(),
    );
    assert_eq!((publish(&server, &alice, &ka), publish(&server, &bob, &kb)), (204, 204));

    // The World: two of alice's, one of bob's replying to her; each reports the other.
    let first = alice.write(&server, "hello", 0);
    let reply = bob.write(&server, "hi alice", first.id.parse().unwrap());
    server.at(START + 10);
    let second = alice.write(&server, "bye", 0);
    let report = |by: &Writer, conversation: &str, id: &str, revealed: Value| {
        let body = json!({ "conversation": conversation, "message": id, "reason": "spam", "revealed": revealed });
        server.send("POST", "/v1/reports", Some(&by.token), &body.to_string()).0
    };
    assert_eq!(report(&bob, "world", &first.id, json!([])), 204);
    assert_eq!(report(&alice, "world", &reply.id, json!([])), 204);

    // A private conversation, both ways, and bob's report of alice's message there.
    let dm = conversation(&alice, &bob);
    let (mut ids, mut sent) = (Vec::new(), Vec::new());
    for (n, from_alice) in [(1, true), (2, false)] {
        let at = START + 20 + n;
        server.at(at);
        let (from, to, keys) = match from_alice {
            true => (&mut alice, &bob, (&ka, &kb)),
            false => (&mut bob, &alice, (&kb, &ka)),
        };
        let envelope = seal(from, to, keys, &format!("message {n}"), at);
        sent.push(envelope.clone());
        let body = serde_json::to_string(&SealedPost { envelope }).unwrap();
        let (status, body) = server.send("POST", &format!("/v1/conversations/{dm}"), Some(&from.token), &body);
        assert_eq!(status, 200, "{body}");
        ids.push(
            serde_json::from_str::<Value>(&body).unwrap()["id"]
                .as_str()
                .unwrap()
                .to_owned(),
        );
    }
    let key = "0909090909090909090909090909090909090909090909090909090909090909";
    let revealed = json!([{ "id": ids[0], "text": "message 1", "franking_key": key }]);
    assert_eq!(report(&bob, &dm, &ids[0], revealed), 204);

    // The rest as the service stores it: follows both ways, a block, a mute, a guild's messages, texts, requests and
    // read marks, an epoch that wraps a key for her, her facts; and a ban in force.
    let store = Store::open(&file.0).unwrap();
    let (a, b) = (hex(alice.account), hex(bob.account));
    let short = alice.account.to_hex_string();
    store
        .write(|db| {
            let tx = db.transaction()?;
            let follow = "INSERT INTO follows (follower, followed, at, signature_r, signature_s, stored_at) VALUES (?1, ?2, 0, '0x1', '0x2', 0)";
            tx.execute(follow, params![a, b])?;
            tx.execute(follow, params![b, a])?;
            tx.execute("INSERT INTO follow_requests VALUES (?1, 0)", [&a])?;
            tx.execute("INSERT INTO blocks VALUES (?1, ?2, 0)", params![b, a])?;
            tx.execute("INSERT INTO mutes VALUES (?1, ?2, 0)", params![a, b])?;
            let envelope = |author: &str, sender: &str| {
                tx.execute(
                    "INSERT INTO envelopes (conversation, author, at, counter, envelope) VALUES ('guild:7', ?1, ?2, 1, ?3)",
                    params![author, (START + 30) as i64, json!({ "message": { "sender": sender } }).to_string()],
                )
            };
            envelope(&a, &short)?;
            envelope(&b, &bob.account.to_hex_string())?;
            let text = "INSERT INTO guild_announcements (guild, author, text, at, head, message, signature) VALUES (7, ?1, 'news', 0, 1, ?2, '{}')";
            tx.execute(text, params![a, json!({ "sender": short }).to_string()])?;
            tx.execute(text, params![b, "{}"])?;
            tx.execute(
                "INSERT INTO guild_descriptions VALUES (7, 'ours', ?1, 0, 1, ?2, '{}')",
                params![a, json!({ "sender": short }).to_string()],
            )?;
            tx.execute("INSERT INTO guild_text_counters VALUES (7, ?1, '1')", [&a])?;
            tx.execute("INSERT INTO guild_reads VALUES (7, ?1, 0)", [&a])?;
            tx.execute(
                "INSERT INTO guild_requests VALUES (?1, 7, 'let me in', 0, ?2, 0, ?3, '{}', 1)",
                params![a, (START + 99_999) as i64, json!({ "player": short }).to_string()],
            )?;
            let invitation = "INSERT INTO guild_invitations VALUES (?1, ?2, ?3, 0, ?4, 0, ?5, '{}', 1)";
            let expiry = (START + 99_999) as i64;
            tx.execute(invitation, params![8, a, b, expiry, json!({ "invitee": short }).to_string()])?;
            tx.execute(invitation, params![9, b, a, expiry, json!({ "inviter": short }).to_string()])?;
            // Two epochs that wrap a key for both, the second created by her (the record's `creator`, short form).
            let epoch = "INSERT INTO epochs (guild, number, record, accepted_at) VALUES (7, ?1, ?2, 0)";
            let record = |number: u32, creator: &str| {
                let wraps = json!([{ "member": a, "key_version": "1" }, { "member": b, "key_version": "1" }]);
                json!({ "epoch": { "guild": "7", "number": number.to_string(), "creator": creator }, "wraps": wraps })
                    .to_string()
            };
            tx.execute(epoch, params![1, record(1, &bob.account.to_hex_string())])?;
            tx.execute(epoch, params![2, record(2, &short)])?;
            tx.execute("INSERT INTO player_facts VALUES (?1, 'alice', 5, 0)", [&a])?;
            tx.execute("INSERT INTO reads VALUES (?1, 'world', 1)", [&a])?;
            tx.commit()?;
            Ok(())
        })
        .unwrap();
    let now = START + 100;
    server.at(now);
    let ops = Moderator::new(&store, "ops", now).unwrap();
    // A conversation in which only she wrote (to carol, who read it): one of her two messages deleted by a moderator.
    let lone = format!("dm:{short}:0xca");
    let carol = format!("0x{:0>64}", "ca");
    let lone_ids: Vec<i64> = store
        .write(|db| {
            let mut ids = Vec::new();
            for n in 1..=2 {
                db.execute(
                    "INSERT INTO envelopes (conversation, author, at, counter, envelope) VALUES (?1, ?2, ?3, ?4, '{}')",
                    params![lone, a, (START + 30) as i64, n],
                )?;
                ids.push(db.last_insert_rowid());
            }
            db.execute("INSERT INTO reads VALUES (?1, ?2, ?3)", params![carol, lone, ids[1]])?;
            db.execute("INSERT INTO sides VALUES (?1, ?2, 0, 0)", params![carol, lone])?;
            Ok(ids)
        })
        .unwrap();
    ops.delete(&lone, lone_ids[0], None).unwrap().unwrap();
    ops.sanction(alice.account, BAN, Some(now + 86_400), Some("spam"))
        .unwrap()
        .unwrap();
    assert!(
        search(&store, &short[2..]).len() > 25,
        "her address is everywhere before"
    );

    let answer = ops.delete_account(alice.account).unwrap().unwrap();
    let removed = &answer["removed"];
    let got = |names: &[&str]| names.iter().map(|n| removed[*n].clone()).collect::<Vec<_>>();
    assert_eq!(removed["world_messages"], 2);
    assert_eq!(
        got(&["private_conversations", "private_messages", "keys"]),
        [json!(2), json!(3), json!(0)],
        "hers emptied; bob's kept, so her key stays"
    );
    assert_eq!(
        got(&["private_conversations_gone_whole", "private_placeholders_gone"]),
        [json!(1), json!(2)],
        "the conversation only she wrote in goes whole, at once"
    );
    let rows = |table: &str| -> i64 {
        let query = format!("SELECT count(*) FROM {table} WHERE conversation = ?1");
        store
            .read(|db| Ok(db.query_row(&query, [&lone], |r| r.get(0))?))
            .unwrap()
    };
    assert_eq!(
        ["envelopes", "reads", "sides"].map(rows),
        [0, 0, 0],
        "carol's side and read mark with it"
    );
    assert_eq!(removed["guild_messages"], 1);
    assert_eq!(got(&["follows", "blocks", "mutes"]), [json!(2), json!(1), json!(1)]);
    assert_eq!(
        got(&["reports", "guild_invitations", "sanctions_sealed"]),
        [json!(1), json!(2), json!(1)],
        "the report she made; bob's reports stay"
    );
    assert_eq!(answer["kept"].as_array().unwrap().len(), 3);
    assert!(answer["not_removable"][0].as_str().unwrap().contains("chain"));

    // Her address, in either form, remains only in the moderation log and, as signed, in bob's side of their private
    // conversation (its id: his envelope, side and report) with her messaging key, needed to check and open his message,
    // and in the guild's epoch records.
    let signed = [
        "envelopes.conversation",
        "envelopes.envelope",
        "epochs.record",
        "keys.account",
        "keys.binding",
        "moderation_log.target",
        "reports.conversation",
        "sides.conversation",
    ];
    assert_eq!(search(&store, &short[2..]), signed);
    let log = paved_social::moderation::log(&store, 10).unwrap();
    let actions: Vec<_> = log
        .iter()
        .map(|e| (e["action"].as_str().unwrap(), e["target"].as_str().unwrap()))
        .collect();
    let deleted = format!("{lone}#{}", lone_ids[0]);
    assert_eq!(
        actions,
        [
            ("delete", deleted.as_str()),
            ("ban", a.as_str()),
            ("delete-account", a.as_str())
        ]
    );
    // The epochs: kept as signed, her wrap included; the latest is due.
    let records: Vec<(String, Option<i64>)> = store
        .read(|db| {
            let mut query = db.prepare("SELECT record, due_at FROM epochs ORDER BY number")?;
            let rows = query.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })
        .unwrap();
    for (record, _) in &records {
        let record: Value = serde_json::from_str(record).unwrap();
        assert_eq!(record["wraps"].as_array().unwrap().len(), 2, "as signed");
    }
    assert_eq!(records[1].1, Some(now as i64), "the latest epoch falls due");

    // Bob's World shows her messages deleted, by no one; his reply and his report of hers stay.
    let (_, body) = page(&server, &bob, "/v1/conversations/world");
    let world: ConversationPage = serde_json::from_str(&body).expect(&body);
    let rows: Vec<_> = world
        .messages
        .iter()
        .map(|r| (r.id.as_str(), r.author.address.as_str(), r.body.is_some()))
        .collect();
    let gone = hex(DELETED_AUTHOR);
    assert_eq!(
        rows,
        [
            (first.id.as_str(), gone.as_str(), false),
            (reply.id.as_str(), b.as_str(), true),
            (second.id.as_str(), gone.as_str(), false)
        ]
    );
    let open = paved_social::moderation::reports(&store, false).unwrap();
    assert_eq!(open.len(), 2, "bob's World and private reports stay");

    // Their private conversation stays as signed: bob reads his message and opens it, hers reads "Message deleted".
    assert!(
        open.iter().any(|r| r["conversation"] == dm.as_str()),
        "his report stays"
    );
    assert_eq!(
        page(&server, &bob, &format!("/v1/keys/{short}")).0,
        200,
        "her key, to open it"
    );
    let (status, body) = page(&server, &bob, &format!("/v1/conversations/{dm}"));
    assert_eq!(status, 200, "{body}");
    let private: ConversationPage = serde_json::from_str(&body).unwrap();
    let rows: Vec<_> = private
        .messages
        .iter()
        .map(|r| (r.id.as_str(), r.author.address == b, r.body.is_some()))
        .collect();
    assert_eq!(rows, [(ids[0].as_str(), false, false), (ids[1].as_str(), true, true)]);
    assert_eq!(private.messages[0].author.address, gone, "hers names no one");
    let Some(ChatBody::Sealed { envelope }) = &private.messages[1].body else {
        panic!("sealed")
    };
    assert_eq!(**envelope, sent[1], "his envelope as he signed it");
    let m = &envelope.message;
    let key = e2e::conversation_key(&m.conversation, bob.account, &kb, &ka.public()).unwrap();
    let sealed = Sealed {
        nonce: STANDARD.decode(&envelope.nonce).unwrap().try_into().unwrap(),
        ciphertext: STANDARD.decode(&envelope.ciphertext).unwrap(),
        commitment: m.commitment.to_be_bytes(),
    };
    let versions = e2e::private_versions(&m.conversation, m.sender, 1, 1).unwrap();
    let header = Header {
        conversation: m.conversation.clone(),
        sender: m.sender,
        scope: Scope::Private { versions },
        at: m.at,
        counter: m.counter as u64,
        reply_to: None,
    };
    assert_eq!(
        e2e::open(&key, &header, &sealed).unwrap().text,
        "message 2",
        "bob opens it"
    );
    // But he can write her no more: her key, kept to open what was sent, takes no new message, so nothing extends what
    // is kept of her beyond the year.
    let envelope = seal(&mut bob, &alice, (&kb, &ka), "still there?", now);
    let body = serde_json::to_string(&SealedPost { envelope }).unwrap();
    let path = format!("/v1/conversations/{dm}");
    assert_eq!(
        refused(server.send("POST", &path, Some(&bob.token), &body)),
        (422, ErrorCode::NoKey)
    );
    let report = paved_social::moderation::report(&store, open[1]["id"].as_i64().unwrap())
        .unwrap()
        .unwrap();
    assert_eq!(report["revealed"], json!([]), "her text it revealed is gone");

    let kept = |query: &str| {
        store
            .read(|db| Ok(db.query_row(query, [], |r| r.get::<_, i64>(0))?))
            .unwrap()
    };
    assert_eq!(
        kept("SELECT count(*) FROM envelopes WHERE conversation = 'guild:7' AND envelope <> ''"),
        1
    );
    assert_eq!(kept("SELECT count(*) FROM guild_announcements"), 1);
    assert_eq!(
        kept("SELECT count(*) FROM keys"),
        2,
        "bob's, and hers while his message is kept"
    );
    // Her session ended; a second run removes nothing more.
    assert_eq!(page(&server, &alice, "/v1/me/follows").0, 401);
    // Bob's read of their conversation and his World cached facts again (name, level: the indexer's, as for any
    // address the chain knows), and her test sessions above made her a player; a second run removes those only.
    // Her ban still holds (these sessions are made at later times: bob's ends with them), kept under the hash of her address.
    assert!(
        !store
            .create_session("again", alice.account, alice.key, now, now + 60)
            .unwrap()
    );
    assert!(
        !store
            .create_session("later", alice.account, alice.key, now + 86_399, now + 86_460)
            .unwrap(),
        "until its end"
    );
    assert!(
        store
            .create_session("after", alice.account, alice.key, now + 86_400, now + 86_460)
            .unwrap()
    );
    store.end_sessions_of(alice.account).unwrap();

    let mut again = ops.delete_account(alice.account).unwrap().unwrap();
    for name in ["facts", "player"] {
        again["removed"][name] = 0.into();
    }
    assert!(
        again["removed"].as_object().unwrap().values().all(|n| *n == 0),
        "{again}"
    );
    assert_eq!(search(&store, &short[2..]), signed);
    assert!(ops.delete_account(DELETED_AUTHOR).unwrap().is_err());

    // Bob's reports are handled and his guild starts its next epoch, without her; two years on, the retention has
    // removed what still named her: his message to her, her key, his side, read mark and reports of their conversation,
    // the epochs before the latest; and it sealed her address in the moderation log.
    for report in paved_social::moderation::reports(&store, false).unwrap() {
        ops.handle(report["id"].as_i64().unwrap(), None).unwrap().unwrap();
    }
    store
        .write(|db| {
            let record = json!({ "epoch": { "guild": "7", "number": "3" }, "wraps": [{ "member": b }] });
            db.execute(
                "INSERT INTO epochs (guild, number, record, accepted_at) VALUES (7, 3, ?1, ?2)",
                params![record.to_string(), now as i64],
            )?;
            Ok(())
        })
        .unwrap();
    // An entry logged after the deletion names her too: a moderator deletes bob's message in their conversation.
    let after = Moderator::new(&store, "ops", now + 10).unwrap();
    after.delete(&dm, ids[1].parse().unwrap(), None).unwrap().unwrap();
    let later = now + 2 * 365 * 86_400;
    let swept = paved_social::retention::sweep(&store, later).unwrap();
    assert_eq!(
        (swept.keys, swept.epochs, swept.log_sealed),
        (1, 2, 5),
        "{}",
        swept.json()
    );
    assert_eq!(
        search(&store, &short[2..]),
        Vec::<String>::new(),
        "her address, nowhere"
    );
    let log = paved_social::moderation::log(&store, 10).unwrap();
    let sealed = paved_social::moderation::sealed_account(&a);
    assert!(log.iter().all(|e| e["target"] != a.as_str()));
    assert_eq!(
        log.iter().filter(|e| e["target"] == sealed.as_str()).count(),
        3,
        "the ban, both runs"
    );
    let message = paved_social::moderation::sealed_account(&deleted);
    assert_eq!(
        log.iter().filter(|e| e["target"] == message.as_str()).count(),
        1,
        "the moderator's deletion of her message, its target sealed"
    );
    assert!(
        store
            .create_session("back", alice.account, alice.key, later, later + 60)
            .unwrap(),
        "her ban ended long ago"
    );
}

#[test]
fn a_sanction_kept_after_a_deletion_is_replaced_by_a_later_one() {
    let file = TempFile::new("deletion-sanction");
    let store = Store::open(&file.0).unwrap();
    let (account, key) = (Felt::from(0xa11cu32), Felt::from(0x5eedu32));
    let full = hex(account);
    let now = START;
    let ops = Moderator::new(&store, "ops", now).unwrap();
    ops.sanction(account, BAN, None, None).unwrap().unwrap();
    ops.sanction(account, MUTE, Some(now + 86_400), None).unwrap().unwrap();
    let answer = ops.delete_account(account).unwrap().unwrap();
    assert_eq!(answer["removed"]["sanctions_sealed"], 2);

    // A ban of 60 seconds, then a mute of 60, replace the ones kept: both end then, and the address is not written back.
    let later = Moderator::new(&store, "ops", now + 10).unwrap();
    later.sanction(account, BAN, Some(now + 70), None).unwrap().unwrap();
    later.sanction(account, MUTE, Some(now + 70), None).unwrap().unwrap();
    let rows: Vec<(String, String, Option<i64>)> = store
        .read(|db| {
            let mut query = db.prepare("SELECT account, kind, until FROM sanctions ORDER BY kind")?;
            let rows = query.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })
        .unwrap();
    let sealed = sealed_account(&full);
    let until = Some((now + 70) as i64);
    assert_eq!(
        rows,
        [
            (sealed.clone(), BAN.to_owned(), until),
            (sealed, MUTE.to_owned(), until)
        ]
    );
    assert!(
        !store
            .create_session("during", account, key, now + 69, now + 120)
            .unwrap()
    );
    assert!(
        store
            .create_session("after", account, key, now + 70, now + 120)
            .unwrap(),
        "the ban ended"
    );
}
