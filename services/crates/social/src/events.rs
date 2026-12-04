//! The conversations' events and their resume (#1233 part 5; `social.md` 5.2): each new message and each deletion is
//! numbered in its conversation (`seq`, from 1, one higher each) in the writer's transaction, so that the socket (part
//! 6) sends events in order and a client that reconnects with the last `seq` it holds is sent what it missed, as it
//! reads now, or told to read the page again (`resync`) when the gap passes `EVENTS_KEPT`.

use paved_protocol::wire::chat::ChatRow;
use rusqlite::{Connection, OptionalExtension, params};

use crate::world::{self, WORLD};

/// The events kept per conversation: a resume from further back is told to `resync`.
pub const EVENTS_KEPT: u64 = 1_000;

/// What an event is about: a new message (as a guest is served it), or the id of one deleted and its author (so that a
/// reader who blocks them is not sent it).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Kind {
    Message(ChatRow),
    Deleted { id: String, author: String },
}

/// An event as the store keeps it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Stored {
    pub seq: u64,
    pub kind: Kind,
}

/// Numbers an event of `conversation` about `message` (call it in the writer's transaction): its `seq`. Drops the
/// events past the latest `EVENTS_KEPT`.
pub fn record(db: &Connection, conversation: &str, message: i64, deleted: bool) -> rusqlite::Result<u64> {
    let seq = head(db, conversation)? + 1;
    db.prepare_cached("INSERT INTO events (conversation, seq, message, deleted) VALUES (?1, ?2, ?3, ?4)")?
        .execute(params![conversation, seq as i64, message, deleted])?;
    db.prepare_cached("DELETE FROM events WHERE conversation = ?1 AND seq <= ?2")?
        .execute(params![conversation, seq.saturating_sub(EVENTS_KEPT) as i64])?;
    Ok(seq)
}

/// The last `seq` of `conversation`, 0 before its first event: where a subscription without a resume starts.
pub fn head(db: &Connection, conversation: &str) -> rusqlite::Result<u64> {
    let sql = "SELECT max(seq) FROM events WHERE conversation = ?1";
    let seq: Option<i64> = db.prepare_cached(sql)?.query_row([conversation], |r| r.get(0))?;
    Ok(seq.map_or(0, |seq| seq as u64))
}

/// The World's events after `after`, oldest first, as they read now (a message since deleted has no body: its
/// deletion follows); `None` when some are no longer kept, or `after` is past the last (the client must `resync`).
/// Its reads share one transaction, one snapshot of the file, so a write that prunes meanwhile cannot open a gap
/// between the check and the rows; the rows are checked to run on from `after` all the same.
pub fn world_since(db: &Connection, after: u64) -> rusqlite::Result<Option<Vec<Stored>>> {
    let snapshot = db.unchecked_transaction()?;
    // Past the last event (any cursor beyond `i64::MAX` included): checked first, so `after` fits the query and `+ 1`.
    if after > head(&snapshot, WORLD)? {
        return Ok(None);
    }
    let sql = "SELECT seq, message, deleted FROM events WHERE conversation = ?1 AND seq > ?2 ORDER BY seq";
    let mut events = snapshot.prepare_cached(sql)?;
    let rows = events.query_map(params![WORLD, after as i64], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
    let rows = rows.collect::<rusqlite::Result<Vec<(i64, i64, bool)>>>()?;
    // A gap (pruned events): the client reads the page again.
    let runs_on = rows
        .iter()
        .zip(after + 1..)
        .all(|((seq, _, _), expected)| *seq as u64 == expected);
    if !runs_on {
        return Ok(None);
    }
    let mut message = snapshot.prepare_cached(&format!("{} AND id = ?2", world::ROWS))?;
    let mut author = snapshot.prepare_cached("SELECT author FROM messages WHERE id = ?1")?;
    let mut out = Vec::new();
    for (seq, id, deleted) in rows {
        let kind = match deleted {
            true => author
                .query_row([id], |r| r.get(0))
                .optional()?
                .map(|author| Kind::Deleted {
                    id: id.to_string(),
                    author,
                }),
            false => message
                .query_row(params!["", id], |r| world::row("", r))
                .optional()?
                .map(Kind::Message),
        };
        out.extend(kind.map(|kind| Stored { seq: seq as u64, kind }));
    }
    Ok(Some(out))
}
