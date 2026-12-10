//! Retention (#1236 part 2; `social.md` 5.2): the job deletes, as the clock moves, the World's messages past 7 days, a
//! guild's past 90 days and a private conversation's past a year, but keeps a message under a report until the report
//! is handled and 90 days more; a handled report's revealed texts go 90 days after it; expired requests, invitations,
//! sessions and sanctions go at once; the World messages around an open report (its context) stay as long as it; a class larger than a transaction's batch is deleted whole, batch after batch.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use common::{START, TempFile};
use paved_social::retention::{self, BATCH, HANDLED_KEPT_S};
use paved_social::rules::{CHAT_RETENTION_GUILD_S, CHAT_RETENTION_PRIVATE_S, CHAT_RETENTION_WORLD_S};
use paved_social::store::{Store, sql};
use rusqlite::params;

const DAY: u64 = 86_400;
const WORLD: u64 = CHAT_RETENTION_WORLD_S as u64;
const GUILD: u64 = CHAT_RETENTION_GUILD_S as u64;
const PRIVATE: u64 = CHAT_RETENTION_PRIVATE_S as u64;
const DM: &str = "dm:0xa:0xb";

/// A World message by `0xa` at `at`: its id.
fn world(store: &Store, at: u64) -> i64 {
    store
        .write(|db| {
            db.execute(
                "INSERT INTO messages (conversation, author, author_level, at, text, original, signed_at, counter, \
                 repeat_key) VALUES ('world', '0xa', 5, ?1, 'hi', 'hi', ?1, '1', x'00')",
                [sql(at)],
            )?;
            Ok(db.last_insert_rowid())
        })
        .unwrap()
}

/// A sealed message of `conversation` at `at`: its id.
fn sealed(store: &Store, conversation: &str, at: u64) -> i64 {
    store
        .write(|db| {
            db.execute(
                "INSERT INTO envelopes (conversation, author, at, counter, envelope) VALUES (?1, '0xa', ?2, 1, '{}')",
                params![conversation, sql(at)],
            )?;
            Ok(db.last_insert_rowid())
        })
        .unwrap()
}

/// A report of `message` in `conversation`, filed at `at`, handled at `handled` if any, revealing it: its id.
fn report(store: &Store, (conversation, message): (&str, i64), at: u64, handled: Option<u64>) -> i64 {
    store
        .write(|db| {
            db.execute(
                "INSERT INTO reports (conversation, message, reporter, reason, at, handled_at, handled_by) \
                 VALUES (?1, ?2, '0xb', 'spam', ?3, ?4, iif(?4 IS NULL, NULL, 'ops'))",
                params![conversation, message, sql(at), handled.map(sql)],
            )?;
            let id = db.last_insert_rowid();
            db.execute(
                "INSERT INTO revealed (report, message, author, at, text) VALUES (?1, ?2, '0xa', ?3, 'hi')",
                params![id, message, sql(at)],
            )?;
            Ok(id)
        })
        .unwrap()
}

fn ids(store: &Store, query: &str) -> Vec<i64> {
    store
        .read(|db| {
            let mut query = db.prepare(query)?;
            let rows = query.query_map([], |r| r.get(0))?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })
        .unwrap()
}

fn count(store: &Store, query: &str) -> i64 {
    store.read(|db| Ok(db.query_row(query, [], |r| r.get(0))?)).unwrap()
}

/// The acceptance: at `now`, no message older than its class's limit remains but one under an open report or one
/// handled within `HANDLED_KEPT_S`, or a World message of such a one's context.
fn none_past_its_limit(store: &Store, now: u64) {
    let held = "EXISTS (SELECT 1 FROM reports r WHERE r.conversation = m.conversation AND r.message = m.id \
        AND (r.handled_at IS NULL OR r.handled_at > ?2))";
    // A World message within 5 of one so held (its context: at most 6 World messages from one to the other).
    let context = "EXISTS (SELECT 1 FROM reports r WHERE r.conversation = 'world' \
        AND (r.handled_at IS NULL OR r.handled_at > ?2) AND (SELECT count(*) FROM messages x WHERE x.conversation = 'world' \
        AND x.id BETWEEN min(m.id, r.message) AND max(m.id, r.message)) <= 6)";
    let past = |table: &str, class: &str, limit: u64| -> i64 {
        let context = if table == "messages" { context } else { "0" };
        let query = format!(
            "SELECT count(*) FROM {table} m WHERE conversation LIKE '{class}%' AND at <= ?1 AND NOT {held} \
             AND NOT {context}"
        );
        let (before, handled) = (sql(now - limit), sql(now - HANDLED_KEPT_S));
        store
            .read(|db| Ok(db.query_row(&query, params![before, handled], |r| r.get(0))?))
            .unwrap()
    };
    assert_eq!(past("messages", "world", WORLD), 0, "World, at {now}");
    assert_eq!(past("envelopes", "guild:", GUILD), 0, "guild, at {now}");
    assert_eq!(past("envelopes", "dm:", PRIVATE), 0, "private, at {now}");
    // Nor any message whose reports were all handled more than 90 days ago, whatever its class's limit.
    let released = |table: &str| -> i64 {
        let query = format!(
            "SELECT count(*) FROM {table} m WHERE EXISTS (SELECT 1 FROM reports r WHERE r.conversation = m.conversation \
             AND r.message = m.id) AND NOT EXISTS (SELECT 1 FROM reports r WHERE r.conversation = m.conversation \
             AND r.message = m.id AND (r.handled_at IS NULL OR r.handled_at > ?1))"
        );
        let handled = sql(now - HANDLED_KEPT_S);
        store
            .read(|db| Ok(db.query_row(&query, [handled], |r| r.get(0))?))
            .unwrap()
    };
    assert_eq!(released("messages") + released("envelopes"), 0, "released, at {now}");
}

#[test]
fn each_class_goes_at_its_limit_and_a_reported_message_stays_until_its_report_is_handled_and_90_days() {
    let file = TempFile::new("retention-classes");
    let store = Store::open(&file.0).unwrap();
    let t0 = START;

    // The World: one plain and a later one; then one whose report is handled a day later and one under an open report,
    // each with its context (the 5 messages on each side of it, kept as long as it).
    let plain = world(&store, t0);
    let later = world(&store, t0 + 2 * DAY);
    let spacers = |store: &Store| (0..5).map(|_| world(store, t0)).collect::<Vec<_>>();
    let before_handled = spacers(&store);
    let handled = world(&store, t0);
    let between = spacers(&store);
    let open = world(&store, t0);
    let after_open = spacers(&store);
    report(&store, ("world", open), t0 + 10, None);
    report(&store, ("world", handled), t0 + 10, Some(t0 + DAY));
    let context: Vec<i64> = [&before_handled[..], &between, &after_open].concat();
    // A guild's and a private conversation's, each plain and under an open report.
    let guild = [sealed(&store, "guild:7", t0), sealed(&store, "guild:7", t0)];
    let private = [sealed(&store, DM, t0), sealed(&store, DM, t0)];
    report(&store, ("guild:7", guild[1]), t0 + 10, None);
    let dm_report = report(&store, (DM, private[1]), t0 + 10, None);

    // A second before each limit nothing goes; at it, the plain message goes.
    let swept = retention::sweep(&store, t0 + WORLD - 1).unwrap();
    assert_eq!((swept.world, swept.guild, swept.private), (0, 0, 0));
    let world_ids = &format!(
        "SELECT id FROM messages WHERE id NOT IN ({}) ORDER BY id",
        context.iter().map(i64::to_string).collect::<Vec<_>>().join(", ")
    );
    assert_eq!(ids(&store, world_ids), [plain, later, handled, open]);
    let swept = retention::sweep(&store, t0 + WORLD).unwrap();
    assert_eq!(swept.world, 1);
    assert_eq!(ids(&store, world_ids), [later, handled, open]);
    none_past_its_limit(&store, t0 + WORLD);

    // The later one goes at its own 7 days; the reported ones stay.
    retention::sweep(&store, t0 + 2 * DAY + WORLD).unwrap();
    assert_eq!(ids(&store, world_ids), [handled, open]);

    // A guild's at 90 days, but its reported message.
    let guild_ids = "SELECT id FROM envelopes WHERE conversation = 'guild:7' ORDER BY id";
    assert_eq!(retention::sweep(&store, t0 + GUILD - 1).unwrap().guild, 0);
    assert_eq!(retention::sweep(&store, t0 + GUILD).unwrap().guild, 1);
    assert_eq!(ids(&store, guild_ids), [guild[1]]);
    none_past_its_limit(&store, t0 + GUILD);

    // The handled report holds its message 90 days after its handling.
    let swept = retention::sweep(&store, t0 + DAY + HANDLED_KEPT_S - 1).unwrap();
    assert_eq!(swept.world, 0);
    let swept = retention::sweep(&store, t0 + DAY + HANDLED_KEPT_S).unwrap();
    assert_eq!(
        (swept.world, swept.revealed),
        (6, 1),
        "the message, the context only it held, and its report's revealed text"
    );
    assert_eq!(ids(&store, world_ids), [open]);
    assert_eq!(
        count(&store, "SELECT count(*) FROM reports"),
        4,
        "the reports themselves stay"
    );

    // A private conversation's at a year, but its reported message.
    let dm_ids = format!("SELECT id FROM envelopes WHERE conversation = '{DM}' ORDER BY id");
    assert_eq!(retention::sweep(&store, t0 + PRIVATE - 1).unwrap().private, 0);
    assert_eq!(retention::sweep(&store, t0 + PRIVATE).unwrap().private, 1);
    assert_eq!(ids(&store, &dm_ids), [private[1]]);
    none_past_its_limit(&store, t0 + PRIVATE);

    // Once handled, the private report's message and texts go 90 days later, the open ones still stay.
    let at = t0 + PRIVATE + DAY;
    store
        .write(|db| {
            db.execute(
                "UPDATE reports SET handled_at = ?2, handled_by = 'ops' WHERE id = ?1",
                params![dm_report, sql(at)],
            )?;
            Ok(())
        })
        .unwrap();
    assert_eq!(retention::sweep(&store, at + HANDLED_KEPT_S - 1).unwrap().private, 0);
    let swept = retention::sweep(&store, at + HANDLED_KEPT_S).unwrap();
    assert_eq!((swept.private, swept.revealed), (1, 1));
    assert_eq!(ids(&store, &dm_ids), Vec::<i64>::new());
    assert_eq!(ids(&store, world_ids), [open]);
    let all = ids(&store, "SELECT id FROM messages ORDER BY id");
    assert_eq!(
        all,
        [&between[..], &[open], &after_open].concat(),
        "the open report's context stays"
    );
    assert_eq!(ids(&store, guild_ids), [guild[1]]);
    none_past_its_limit(&store, at + HANDLED_KEPT_S);
    let revealed = "SELECT message FROM revealed ORDER BY report";
    assert_eq!(ids(&store, revealed), [open, guild[1]], "the open reports keep theirs");
}

#[test]
fn a_reported_message_goes_90_days_after_its_handling_even_before_its_class_limit() {
    let file = TempFile::new("retention-released");
    let store = Store::open(&file.0).unwrap();
    // A private message of 100 days and a guild's of 30, each reported and handled 91 days ago; a private one with a
    // second report still open; a plain private one of the same age, under its year.
    let now = START + 400 * DAY;
    let private = sealed(&store, DM, now - 100 * DAY);
    let guild = sealed(&store, "guild:7", now - 30 * DAY);
    let reopened = sealed(&store, DM, now - 100 * DAY);
    let plain = sealed(&store, DM, now - 100 * DAY);
    let handled = Some(now - 91 * DAY);
    report(&store, (DM, private), now - 99 * DAY, handled);
    report(&store, ("guild:7", guild), now - 29 * DAY, Some(now - HANDLED_KEPT_S));
    report(&store, (DM, reopened), now - 99 * DAY, handled);
    store
        .write(|db| {
            db.execute(
                "INSERT INTO reports (conversation, message, reporter, reason, at) VALUES (?1, ?2, '0xc', 'scam', ?3)",
                params![DM, reopened, sql(now - 98 * DAY)],
            )?;
            Ok(())
        })
        .unwrap();

    let swept = retention::sweep(&store, now).unwrap();
    assert_eq!((swept.private, swept.guild), (1, 1));
    assert_eq!(ids(&store, "SELECT id FROM envelopes ORDER BY id"), [reopened, plain]);
    none_past_its_limit(&store, now);
}

#[test]
fn a_world_reports_context_stays_as_long_as_its_message() {
    let file = TempFile::new("retention-context");
    let store = Store::open(&file.0).unwrap();
    // 13 World messages; the 7th reported (open), the 8th reported and handled at once.
    let all: Vec<i64> = (0..13).map(|n| world(&store, START + n)).collect();
    let open = report(&store, ("world", all[6]), START + 20, None);
    report(&store, ("world", all[7]), START + 20, Some(START + 20));
    let around = |store: &Store| {
        let report = paved_social::moderation::report(store, open).unwrap().unwrap();
        report["around"].as_array().unwrap().len()
    };
    assert_eq!(around(&store), 10);

    // Past the World's 7 days, and past the handled one's 90 days: only what is outside the open report's context goes;
    // the handled one stays, the open one's context.
    let later = START + 20 + HANDLED_KEPT_S;
    let swept = retention::sweep(&store, later).unwrap();
    assert_eq!(swept.world, 2, "the first and the last");
    let kept: Vec<i64> = all[1..12].to_vec();
    assert_eq!(ids(&store, "SELECT id FROM messages ORDER BY id"), kept);
    assert_eq!(around(&store), 10, "the moderator still reads its context");

    // Handled, it and its context go 90 days later, not before.
    store
        .write(|db| {
            db.execute(
                "UPDATE reports SET handled_at = ?2 WHERE id = ?1",
                params![open, sql(later)],
            )?;
            Ok(())
        })
        .unwrap();
    assert_eq!(retention::sweep(&store, later + HANDLED_KEPT_S - 1).unwrap().world, 0);
    assert_eq!(retention::sweep(&store, later + HANDLED_KEPT_S).unwrap().world, 11);
    assert_eq!(count(&store, "SELECT count(*) FROM messages"), 0);
}

#[test]
fn a_deleted_players_key_goes_with_the_last_message_kept_to_them() {
    let file = TempFile::new("retention-keys");
    let store = Store::open(&file.0).unwrap();
    let (a, b) = (format!("0x{:0>64}", "a"), format!("0x{:0>64}", "b"));
    store
        .write(|db| {
            // 0xa's data deleted (no player row), a message of their conversation with 0xb still kept; 0xb a player.
            db.execute("INSERT INTO players (account, since) VALUES (?1, 0)", [&b])?;
            let key = "INSERT INTO keys (account, version, binding, accepted_at) VALUES (?1, 1, '{}', 0)";
            db.execute(key, [&a])?;
            db.execute(key, [&b])?;
            Ok(())
        })
        .unwrap();
    let kept = sealed(&store, DM, START);
    let keys = "SELECT count(*) FROM keys";
    assert_eq!(retention::sweep(&store, START + PRIVATE - 1).unwrap().keys, 0);
    assert_eq!(count(&store, keys), 2, "while the message to them is kept");
    let swept = retention::sweep(&store, START + PRIVATE).unwrap();
    assert_eq!((swept.private, swept.keys), (1, 1));
    assert_eq!(ids(&store, "SELECT id FROM envelopes"), Vec::<i64>::new(), "{kept}");
    assert_eq!(count(&store, keys), 1, "a player's key stays");
}

#[test]
fn a_deleted_accounts_moderation_history_is_sealed_in_transactions_of_a_batch_at_most() {
    let file = TempFile::new("retention-log");
    let store = Store::open(&file.0).unwrap();
    let account = format!("0x{:0>64}", "a");
    let entries = 2 * BATCH + 201;
    store
        .write(|db| {
            let tx = db.transaction()?;
            let entry =
                "INSERT INTO moderation_log (at, moderator, action, target, detail) VALUES (?1, 'ops', ?2, ?3, '{}')";
            // Its history: mutes, then messages of its private conversations deleted, then its deletion.
            for n in 0..entries - 1 {
                let target = match n % 2 {
                    0 => account.clone(),
                    _ => format!("dm:0xa:0xb#{n}"),
                };
                tx.execute(entry, params![sql(START), "mute", target])?;
            }
            tx.execute(entry, params![sql(START), "delete-account", account])?;
            tx.commit()?;
            Ok(())
        })
        .unwrap();
    let clear = "SELECT count(*) FROM moderation_log WHERE target NOT LIKE 'sha256:%'";

    // One transaction seals a batch at most, the deletion's own entry last.
    assert_eq!(retention::seal_log_batch(&store, &account).unwrap(), BATCH as u64);
    assert_eq!(count(&store, clear), entries - BATCH);
    let marked = "SELECT count(*) FROM moderation_log WHERE action = 'delete-account' AND target NOT LIKE 'sha256:%'";
    assert_eq!(
        count(&store, marked),
        1,
        "still due, an interrupted run takes it up again"
    );

    // The job takes up the rest, batch after batch: the whole history ends sealed.
    let swept = retention::sweep(&store, START + PRIVATE).unwrap();
    assert_eq!(swept.log_sealed, (entries - BATCH) as u64);
    assert_eq!(count(&store, clear), 0);
    assert_eq!(retention::sweep(&store, START + PRIVATE + DAY).unwrap().log_sealed, 0);
}

#[test]
fn expired_requests_invitations_sessions_and_sanctions_go_at_once() {
    let file = TempFile::new("retention-expired");
    let store = Store::open(&file.0).unwrap();
    let now = START;
    store
        .write(|db| {
            let request = "INSERT INTO guild_requests (player, guild, message, nonce, expiry, sent_at, request, \
                signature, head) VALUES (?1, 7, '', 0, ?2, 0, '{}', '{}', 1)";
            db.execute(request, params!["0xa", sql(now)])?;
            db.execute(request, params!["0xb", sql(now + 1)])?;
            let invitation = "INSERT INTO guild_invitations (guild, invitee, inviter, nonce, expiry, sent_at, \
                invitation, signature, head) VALUES (7, ?1, '0xc', 0, ?2, 0, '{}', '{}', 1)";
            db.execute(invitation, params!["0xa", sql(now - 5)])?;
            db.execute(invitation, params!["0xb", sql(now + 60)])?;
            let session = "INSERT INTO sessions VALUES (?1, '0xa', '0x1', 0, ?2)";
            db.execute(session, params![vec![1u8], sql(now)])?;
            db.execute(session, params![vec![2u8], sql(now + 1)])?;
            let sanction = "INSERT INTO sanctions (account, kind, until, at) VALUES (?1, ?2, ?3, 0)";
            db.execute(sanction, params!["0xa", "mute", sql(now)])?;
            db.execute(sanction, params!["0xa", "ban", Option::<i64>::None])?;
            db.execute(sanction, params!["0xb", "ban", sql(now + 1)])?;
            db.execute("INSERT INTO challenges VALUES ('0x1', 'o', ?1)", [sql(now)])?;
            db.execute("INSERT INTO follow_requests VALUES ('0xa', ?1)", [sql(now - 60)])?;
            db.execute("INSERT INTO follow_requests VALUES ('0xa', ?1)", [sql(now - 59)])?;
            Ok(())
        })
        .unwrap();
    let swept = retention::sweep(&store, now).unwrap();
    assert_eq!(
        (swept.requests, swept.invitations, swept.sessions, swept.challenges),
        (1, 1, 1, 1)
    );
    assert_eq!((swept.follow_requests, swept.sanctions), (1, 1));
    let left = |query: &str| -> Vec<String> {
        store
            .read(|db| {
                let mut query = db.prepare(query)?;
                let rows = query.query_map([], |r| r.get(0))?;
                Ok(rows.collect::<rusqlite::Result<_>>()?)
            })
            .unwrap()
    };
    assert_eq!(left("SELECT player FROM guild_requests"), ["0xb"]);
    assert_eq!(left("SELECT invitee FROM guild_invitations"), ["0xb"]);
    assert_eq!(
        left("SELECT account || ' ' || kind FROM sanctions ORDER BY account"),
        ["0xa ban", "0xb ban"],
        "a ban with no end, and one still in force, stay"
    );
    assert_eq!(count(&store, "SELECT count(*) FROM sessions"), 1);
}

#[test]
fn a_class_larger_than_a_batch_goes_whole_in_several_transactions() {
    let file = TempFile::new("retention-batches");
    let store = Store::open(&file.0).unwrap();
    let n = 2 * BATCH + 7;
    store
        .write(|db| {
            let tx = db.transaction()?;
            for _ in 0..n {
                tx.execute(
                    "INSERT INTO messages (conversation, author, author_level, at, signed_at, counter, repeat_key) \
                     VALUES ('world', '0xa', 5, ?1, ?1, '1', x'00')",
                    [sql(START)],
                )?;
            }
            tx.commit()?;
            Ok(())
        })
        .unwrap();
    let kept = world(&store, START + WORLD);
    assert_eq!(retention::sweep(&store, START + WORLD).unwrap().world, n as u64);
    assert_eq!(ids(&store, "SELECT id FROM messages"), [kept]);
    assert_eq!(retention::sweep(&store, START + WORLD).unwrap(), Default::default());
}
