//! The players' ranking by crowns (#1228, part 5): `ranking.sql`'s table, kept at write time from the Matchmaker's events
//! (`guilds::crowns`), read as of the served block. The order is the count descending, then the chain order of the event
//! that brought the player to it: who reached a count first stands first. A village counts as its last event left it
//! (`crowns_of`): one not rolled into the season since its start keeps its count until a call rolls it (a draw, a
//! settlement, `close_season`), whose reset is then a `CrownsSet` as any other.
//!
//! The store can hold blocks above the served one: a player whose row was written above it ("late", a few at most: the
//! blocks not yet checked) is read from `crowns` as of the served block, and merged into the index's order.
//!
//! The routes: `/v1/ranking/players?limit&offset` (a page), `/v1/ranking/players/{id}` (a player's place) and
//! `/v1/ranking/among?players=` (the listed players ranked among themselves: a player's friends, asked by the social
//! service, at most the follows' cap and the viewer).

use std::collections::BTreeSet;

use rusqlite::{Connection, OptionalExtension, Transaction, named_params, params};

use crate::api::{BadRequest, Failure, Read, integer, limit_of, parameters};
use crate::json::{Obj, list};
use crate::names::Resolver;
use crate::players::{display_name, player_id};

type Answer = std::result::Result<String, Failure>;

/// The most players `/v1/ranking/among` ranks: the follows' cap (the social service's `FOLLOW_LIMIT`) and the viewer.
pub const AMONG_MAX: usize = 501;
/// The largest page offset (the leaderboards').
const OFFSET_MAX: u64 = 1 << 31;

/// A player's standing: their count, then the position of the event that brought them to it.
type Standing = (i64, [i64; 3]);

/// The order's key: the ranking's first is the least.
fn key((crowns, at): &Standing) -> (i64, [i64; 3]) {
    (-crowns, *at)
}

/// The standing as of block `:h` of each player whose row was written above it (`:p` alone if given): the first row of
/// their last run of equal counts at or below `:h`; none for a player with no row there.
macro_rules! late_sql {
    () => {
        "SELECT player_id, crowns, block, tx, idx FROM (
           SELECT c.player_id, c.crowns, c.block, c.tx, c.idx,
             ROW_NUMBER() OVER (PARTITION BY c.player_id ORDER BY c.block, c.tx, c.idx) AS n
           FROM crowns c
           WHERE c.player_id IN (SELECT player_id FROM ranking WHERE block > :h AND (:p IS NULL OR player_id = :p))
             AND c.block <= :h
             AND NOT EXISTS (SELECT 1 FROM crowns d WHERE d.player_id = c.player_id AND d.block <= :h
               AND (d.block, d.tx, d.idx) > (c.block, c.tx, c.idx) AND d.crowns != c.crowns))
         WHERE n = 1"
    };
}

/// Follows a village's new `crowns` row (`guilds::crowns`), at `[block, tx, idx]`: its count, if it changed.
pub(crate) fn follow(tx: &Transaction<'_>, player: &str, crowns: i64, [at, t, i]: [i64; 3]) -> rusqlite::Result<()> {
    if crate::attacks::npc(player) {
        return Ok(());
    }
    tx.prepare_cached(
        "INSERT INTO ranking VALUES (?1, ?2, ?3, ?4, ?5) ON CONFLICT (player_id) DO UPDATE
           SET crowns = excluded.crowns, block = excluded.block, tx = excluded.tx, idx = excluded.idx
           WHERE crowns != excluded.crowns",
    )?
    .execute(params![player, crowns, at, t, i])?;
    Ok(())
}

/// After a rewind to `to` (`crowns` already back there): each row written above it rebuilt from `crowns`, or deleted
/// with the player's last row.
pub(crate) fn rewind(tx: &Transaction<'_>, to: i64) -> rusqlite::Result<()> {
    let p: Option<&str> = None;
    tx.prepare_cached(concat!("INSERT OR REPLACE INTO ranking ", late_sql!()))?
        .execute(named_params! {":h": to, ":p": p})?;
    tx.prepare_cached("DELETE FROM ranking WHERE block > ?1")?
        .execute([to])?;
    Ok(())
}

/// The late players' standings at `head` (`player` alone if given).
fn late(db: &Connection, head: i64, player: Option<&str>) -> rusqlite::Result<Vec<(String, Standing)>> {
    db.prepare_cached(late_sql!())?
        .query_map(named_params! {":h": head, ":p": player}, |r| {
            Ok((r.get(0)?, (r.get(1)?, [r.get(2)?, r.get(3)?, r.get(4)?])))
        })?
        .collect()
}

/// `player`'s standing at `head`, if any.
fn standing(db: &Connection, head: i64, player: &str) -> rusqlite::Result<Option<Standing>> {
    let sql = "SELECT crowns, block, tx, idx FROM ranking WHERE player_id = ?1 AND block <= ?2";
    let row = db
        .prepare_cached(sql)?
        .query_row(params![player, head], |r| {
            Ok((r.get(0)?, [r.get(1)?, r.get(2)?, r.get(3)?]))
        })
        .optional()?;
    Ok(match row {
        Some(row) => Some(row),
        None => late(db, head, Some(player))?.pop().map(|(_, s)| s),
    })
}

/// The players ahead of `s` at `head` (the late ones given): its place less one.
fn ahead(db: &Connection, head: i64, s: &Standing, late: &[(String, Standing)]) -> rusqlite::Result<usize> {
    let sql = "SELECT (SELECT count(*) FROM ranking WHERE crowns > :c AND +block <= :h)
                    + (SELECT count(*) FROM ranking WHERE crowns = :c AND (block, tx, idx) < (:b, :t, :i) AND +block <= :h)";
    let (c, [b, t, i]) = *s;
    let indexed: i64 = db
        .prepare_cached(sql)?
        .query_row(named_params! {":c": c, ":h": head, ":b": b, ":t": t, ":i": i}, |r| {
            r.get(0)
        })?;
    Ok(indexed as usize + late.iter().filter(|(_, l)| key(l) < key(s)).count())
}

/// The players ranked at `head` (the late ones given).
fn total(db: &Connection, head: i64, late: &[(String, Standing)]) -> rusqlite::Result<usize> {
    let indexed: i64 = db
        .prepare_cached("SELECT (SELECT count(*) FROM ranking) - (SELECT count(*) FROM ranking WHERE block > ?1)")?
        .query_row([head], |r| r.get(0))?;
    Ok(indexed as usize + late.len())
}

/// An entry: the place (1 first), the player, their count, their name (on chain, else their Cartridge username).
fn entry(db: &Connection, head: i64, place: usize, player: &str, s: &Standing, names: Option<&Resolver>) -> Answer {
    Ok(Obj::new()
        .raw("place", place)
        .str("player_id", player)
        .raw("crowns", s.0)
        .raw("name", display_name(db, head, player, names)?)
        .end())
}

/// `GET /v1/ranking/players?limit&offset`: a page of the ranking, the players ranked, the next page's offset.
fn page(db: &Connection, head: i64, limit: usize, offset: usize, names: Option<&Resolver>) -> Answer {
    let mut late = late(db, head, None)?;
    late.sort_by_key(|(_, s)| key(s));
    // The merged place `m` of an index row is its index place plus the late rows ahead of it: an index row of the page
    // is at most `late.len()` places before `offset` in the index.
    let skip = offset.saturating_sub(late.len());
    let sql = "SELECT player_id, crowns, block, tx, idx FROM ranking WHERE +block <= ?1
               ORDER BY crowns DESC, block, tx, idx LIMIT ?2 OFFSET ?3";
    let wanted = limit + late.len();
    let indexed = db
        .prepare_cached(sql)?
        .query_map(params![head, wanted as i64, skip as i64], |r| {
            Ok((r.get::<_, String>(0)?, (r.get(1)?, [r.get(2)?, r.get(3)?, r.get(4)?])))
        })?
        .collect::<rusqlite::Result<Vec<(String, Standing)>>>()?;
    let keys: Vec<_> = indexed.iter().map(|(_, s)| key(s)).collect();
    let mut placed = Vec::new();
    for (j, (player, s)) in indexed.iter().enumerate() {
        placed.push((skip + j + late.partition_point(|(_, l)| key(l) < key(s)), player, s));
    }
    // A late row before the rows read (when some were skipped), or after them (when the page was full), is off the
    // page; any other is placed among them.
    for (n, (player, s)) in late.iter().enumerate() {
        let before = keys.partition_point(|k| *k < key(s));
        if (before == 0 && skip > 0) || (before == keys.len() && keys.len() == wanted) {
            continue;
        }
        placed.push((skip + before + n, player, s));
    }
    placed.retain(|(at, ..)| (offset..offset + limit).contains(at));
    placed.sort_by_key(|(at, ..)| *at);
    let entries = placed
        .iter()
        .map(|(at, player, s)| entry(db, head, at + 1, player, s, names))
        .collect::<std::result::Result<Vec<_>, _>>()?;
    let total = total(db, head, &late)?;
    let next = offset + entries.len();
    Ok(Obj::new()
        .raw("total", total)
        .raw("entries", list(&entries))
        .opt("next_offset", (entries.len() == limit && next < total).then_some(next))
        .end())
}

/// `GET /v1/ranking/players/{id}`: the player's entry (null when they have no crowns at the served block) and the
/// players ranked.
fn place(db: &Connection, head: i64, player: &str, names: Option<&Resolver>) -> Answer {
    let late = late(db, head, None)?;
    let entry = match standing(db, head, player)? {
        Some(s) => Some(entry(db, head, ahead(db, head, &s, &late)? + 1, player, &s, names)?),
        None => None,
    };
    Ok(Obj::new()
        .str("player_id", player)
        .opt("entry", entry)
        .raw("total", total(db, head, &late)?)
        .end())
}

/// `GET /v1/ranking/among?players=`: the listed players that have crowns at the served block, ranked among themselves by
/// the same order (`place` in the list).
fn among(db: &Connection, head: i64, players: &BTreeSet<String>, names: Option<&Resolver>) -> Answer {
    let mut ranked = Vec::new();
    for player in players {
        if let Some(s) = standing(db, head, player)? {
            ranked.push((player, s));
        }
    }
    ranked.sort_by_key(|(_, s)| key(s));
    let entries = ranked
        .iter()
        .enumerate()
        .map(|(at, (player, s))| entry(db, head, at + 1, player, s, names))
        .collect::<std::result::Result<Vec<_>, _>>()?;
    Ok(Obj::new().raw("entries", list(&entries)).end())
}

fn read(f: impl FnOnce(&Connection, i64, Option<&Resolver>) -> Answer + Send + 'static) -> Read {
    Box::new(move |db, served, names| f(db, i64::try_from(served.number).unwrap_or(i64::MAX), names))
}

/// The read of a ranking route (`parts`: the path split at `/`, `["", "v1", "ranking", ...]`); None when there is none.
pub fn route(parts: &[&str], query: &str) -> std::result::Result<Option<Read>, BadRequest> {
    let none: &[&str] = &[];
    Ok(Some(match parts {
        ["", "v1", "ranking", "players"] => {
            let p = parameters(query, none, &["limit", "offset"])?;
            let limit = limit_of(p.get("limit").map(String::as_str))? as usize;
            let offset = p
                .get("offset")
                .map_or(Ok(0), |o| integer(Some(o), "offset", 0, OFFSET_MAX))? as usize;
            read(move |db, head, names| page(db, head, limit, offset, names))
        }
        ["", "v1", "ranking", "players", id] => {
            let player = player_id(id)?;
            parameters(query, none, none)?;
            read(move |db, head, names| place(db, head, &player, names))
        }
        ["", "v1", "ranking", "among"] => {
            let p = parameters(query, &["players"], none)?;
            let listed = p.get("players").map_or("", String::as_str).split(',');
            let players = listed.map(player_id).collect::<std::result::Result<BTreeSet<_>, _>>()?;
            if players.len() > AMONG_MAX {
                return Err(BadRequest(format!("players must list at most {AMONG_MAX} players")));
            }
            read(move |db, head, names| among(db, head, &players, names))
        }
        _ => return Ok(None),
    }))
}
