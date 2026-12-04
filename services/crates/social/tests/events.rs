//! The World's events (#1233 part 5): each message and deletion is numbered in order; a resume from a `seq` gets what
//! came after it, as it reads now, nothing twice; a resume past the last event, or from before the events kept, is none.

// A test crate: its helpers fail the test by panicking.
#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::sync::Arc;
use std::sync::atomic::AtomicU64;

use common::{START, Server, TempFile, Writer};
use paved_protocol::wire::chat::ChatBody;
use paved_social::events::{EVENTS_KEPT, Kind, Stored, head, record, world_since};

/// The events after `after`, as `(seq, the message's id and text, or the deleted id)`.
fn since(server: &Server, after: u64) -> Option<Vec<(u64, String, Option<String>)>> {
    let read = server
        .social
        .db(move |store| store.read(|db| Ok(world_since(db, after)?)));
    let events = server.runtime.block_on(read).unwrap()?;
    let text = |body: Option<ChatBody>| match body {
        Some(ChatBody::Text { text, .. }) => Some(text),
        _ => None,
    };
    let event = |Stored { seq, kind }| match kind {
        Kind::Message(row) => (seq, row.id, text(row.body)),
        Kind::Deleted { id, .. } => (seq, id, Some("deleted".into())),
    };
    Some(events.into_iter().map(event).collect())
}

fn last(server: &Server) -> u64 {
    let read = server.social.db(|store| store.read(|db| Ok(head(db, "world")?)));
    server.runtime.block_on(read).unwrap()
}

#[test]
fn a_resume_gets_what_came_after_it_as_it_reads_now() {
    let file = TempFile::new("events-resume");
    let server = Server::start(&file, Arc::new(AtomicU64::new(START)));
    let mut alice = Writer::new(&server, 0, 2);
    assert_eq!((last(&server), since(&server, 0)), (0, Some(Vec::new())));
    let one = alice.write(&server, "one", 0);
    server.at(START + 10);
    let two = alice.write(&server, "two", 0);
    server.at(START + 20);
    let three = alice.write(&server, "three", 0);
    let path = format!("/v1/conversations/world/messages/{}/delete", two.id);
    assert_eq!(server.request("POST", &path, Some(&alice.token)).0, 204);
    // A refused write or deletion is no event.
    assert_eq!(server.request("POST", &path, Some(&alice.token)).0, 422);
    assert_eq!(last(&server), 4);

    // The message deleted since is sent without its text, its deletion after it.
    let text = |t: &str| Some(t.to_owned());
    let after_one = vec![
        (2, two.id.clone(), None),
        (3, three.id.clone(), text("three")),
        (4, two.id.clone(), text("deleted")),
    ];
    assert_eq!(since(&server, 1), Some(after_one.clone()));
    let mut all = vec![(1, one.id.clone(), text("one"))];
    all.extend(after_one);
    assert_eq!(since(&server, 0), Some(all));
    assert_eq!(since(&server, 4), Some(Vec::new()));
    assert_eq!(since(&server, 5), None, "past the last event");
    assert_eq!(since(&server, i64::MAX as u64 + 1), None, "past an i64");
    assert_eq!(since(&server, u64::MAX), None, "the largest cursor");

    // `EVENTS_KEPT` more drop the oldest (5 to 1,004 are kept): a client holding 3 cannot resume, one holding 4 can.
    let more = server
        .social
        .db(|store| store.write(|db| Ok((0..EVENTS_KEPT).try_for_each(|_| record(db, "world", 1, true).map(drop))?)));
    server.runtime.block_on(more).unwrap();
    assert_eq!(last(&server), 4 + EVENTS_KEPT);
    assert_eq!(since(&server, 3), None, "from before the events kept");
    assert_eq!(since(&server, 4).map(|events| events.len() as u64), Some(EVENTS_KEPT));
}

#[test]
fn a_resume_at_the_edge_of_the_events_kept_is_whole_or_none_while_a_writer_prunes() {
    let file = TempFile::new("events-race");
    let store = Arc::new(paved_social::store::Store::open(&file.0).unwrap());
    let writer = {
        let store = store.clone();
        std::thread::spawn(move || {
            for _ in 0..3 * EVENTS_KEPT {
                store
                    .write(|db| {
                        let tx = db.transaction()?;
                        record(&tx, "world", 1, true)?;
                        Ok(tx.commit()?)
                    })
                    .unwrap();
            }
        })
    };
    let (mut whole, mut none) = (0, 0);
    while !writer.is_finished() {
        let last = store.read(|db| Ok(head(db, "world")?)).unwrap();
        // The oldest event a client may still resume from: the next write prunes the one after it.
        let after = last.saturating_sub(EVENTS_KEPT);
        match store.read(|db| Ok(world_since(db, after)?)).unwrap() {
            Some(events) => {
                let seqs: Vec<u64> = events.iter().map(|e| e.seq).collect();
                assert_eq!(
                    seqs,
                    (after + 1..after + 1 + seqs.len() as u64).collect::<Vec<_>>(),
                    "from {after}"
                );
                whole += 1;
            }
            None => none += 1,
        }
    }
    writer.join().unwrap();
    assert!(whole > 0, "{whole} whole, {none} none");
}
