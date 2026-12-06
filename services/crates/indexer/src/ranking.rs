//! The players' ranking by crowns (#1228, part 5): `ranking.sql`'s table, kept at write time from the Matchmaker's events
//! (`guilds::crowns`), read as of the served block. A player counts the crowns `Matchmaker.league` gives at the served
//! block's time (`seasons::crowns_at`: a season ended since their last roll resets them). The order: the count
//! descending, then the chain order of the event that brought the player to it, then the player's address.
//!
//! A read corrects the index's order for two kinds of rows, a few at most, merged into it: those written above the served
//! block (read from `crowns` as of it), and those a season's reset lowers (whose count and hold pass `RESET_CROWNS`).
//!
//! The routes: `/v1/ranking/players?limit&offset`, `/v1/ranking/players/{id}` and `/v1/ranking/among?players=` (the
//! listed players ranked among themselves, the friends' ranking: at most the follows' cap and the viewer).

use std::collections::BTreeSet;

use rusqlite::{Connection, OptionalExtension, Row, Transaction, named_params, params};

use crate::api::{BadRequest, Failure, Read, integer, limit_of, parameters};
use crate::json::{Obj, list};
use crate::names::Resolver;
use crate::players::{display_name, player_id};
use crate::seasons::{RESET_CROWNS, crowns_at};

type Answer = std::result::Result<String, Failure>;

/// The most players `/v1/ranking/among` ranks: the follows' cap (the social service's `FOLLOW_LIMIT`) and the viewer.
pub const AMONG_MAX: usize = 501;
const OFFSET_MAX: u64 = 1 << 31;

/// A player's place in the order (the least first): minus their count, the position of the event that brought them to
/// it, the player.
type Key = (i64, [i64; 3], String);

/// A row of `ranking` (or of `late!`): its key as stored, its hold, its roll time.
fn row(r: &Row) -> rusqlite::Result<(Key, i64, i64)> {
    let key = (-r.get::<_, i64>(1)?, [r.get(2)?, r.get(3)?, r.get(4)?], r.get(0)?);
    Ok((key, r.get(5)?, r.get(6)?))
}

/// The ranking's row as of block `:h` of each player whose row was written above it (`:p` alone if given): the first row
/// of their last run of equal counts at or below `:h`, with the hold and roll of their last; none without a row there.
macro_rules! late {
    () => {
        "SELECT player_id, crowns, block, tx, idx, held, rolled, wrote FROM (
           SELECT c.player_id, c.crowns, c.block, c.tx, c.idx, ROW_NUMBER() OVER (PARTITION BY c.player_id
               ORDER BY c.block, c.tx, c.idx) AS n,
             FIRST_VALUE(c.held) OVER last AS held, FIRST_VALUE(c.rolled_time) OVER last AS rolled,
             FIRST_VALUE(c.block) OVER last AS wrote
           FROM crowns c
           WHERE c.player_id IN (SELECT player_id FROM ranking WHERE wrote > :h AND (:p IS NULL OR player_id = :p))
             AND c.block <= :h AND NOT EXISTS (SELECT 1 FROM crowns d WHERE d.player_id = c.player_id AND d.block <= :h
               AND (d.block, d.tx, d.idx) > (c.block, c.tx, c.idx) AND d.crowns != c.crowns)
           WINDOW last AS (PARTITION BY c.player_id ORDER BY c.block DESC, c.tx DESC, c.idx DESC))
         WHERE n = 1"
    };
}

/// Follows a village's new `crowns` row (`guilds::crowns`): its count, hold and roll time at `[block, tx, idx]`; its
/// position moves with its count only.
pub(crate) fn follow(
    tx: &Transaction,
    player: &str,
    [count, held, rolled]: [i64; 3],
    at: [i64; 3],
) -> rusqlite::Result<()> {
    if crate::attacks::npc(player) {
        return Ok(());
    }
    tx.prepare_cached(
        "INSERT INTO ranking VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?3) ON CONFLICT (player_id) DO UPDATE SET
           block = iif(crowns = excluded.crowns, block, excluded.block), tx = iif(crowns = excluded.crowns, tx, excluded.tx),
           idx = iif(crowns = excluded.crowns, idx, excluded.idx), crowns = excluded.crowns, held = excluded.held,
           rolled = excluded.rolled, wrote = excluded.wrote",
    )?
    .execute(params![player, count, at[0], at[1], at[2], held, rolled])?;
    Ok(())
}

/// After a rewind to `to` (`crowns` already back there): each row written above it rebuilt from `crowns`, or deleted.
pub(crate) fn rewind(tx: &Transaction, to: i64) -> rusqlite::Result<()> {
    tx.prepare_cached(concat!("INSERT OR REPLACE INTO ranking ", late!()))?
        .execute(named_params! {":h": to, ":p": None::<String>})?;
    tx.prepare_cached("DELETE FROM ranking WHERE wrote > ?1")?
        .execute([to])?;
    Ok(())
}

/// What a read at block `head` corrects: the late and the reset players at their key then (`moved`), the reset ones'
/// rows as stored (`stale`), both sorted; and the players ranked then.
struct View {
    head: i64,
    moved: Vec<Key>,
    stale: Vec<Key>,
    total: usize,
}

/// The keys of `keys` (sorted) before `key`.
fn below(keys: &[Key], key: &Key) -> usize {
    keys.partition_point(|k| k < key)
}

fn view(db: &Connection, head: i64, time: i64) -> rusqlite::Result<View> {
    let clock = "SELECT start FROM season_clocks WHERE block <= ?1 ORDER BY block DESC, tx DESC, idx DESC LIMIT 1";
    let start: i64 = db.query_row(clock, [head], |r| r.get(0)).optional()?.unwrap_or(0);
    let u = |n: i64| u64::try_from(n).unwrap_or_default();
    let now = |((c, at, p), held, rolled): (Key, i64, i64)| (-crowns_at(-c, held, u(rolled), u(start), u(time)), at, p);
    let mut moved: Vec<Key> = db
        .prepare_cached(late!())?
        .query_map(named_params! {":h": head, ":p": None::<String>}, row)?
        .map(|r| r.map(now))
        .collect::<rusqlite::Result<_>>()?;
    let sql = "SELECT (SELECT count(*) FROM ranking) - (SELECT count(*) FROM ranking WHERE wrote > ?1)";
    let total = db.query_row(sql, [head], |r| r.get::<_, i64>(0))? as usize + moved.len();
    let sql =
        "SELECT player_id, crowns, block, tx, idx, held, rolled FROM ranking WHERE crowns + held > ?1 AND +wrote <= ?2";
    let mut stale = Vec::new();
    for found in db.prepare_cached(sql)?.query_map(params![RESET_CROWNS, head], row)? {
        let found = found?;
        let (stored, key) = (found.0.clone(), now(found));
        if key != stored {
            stale.push(stored);
            moved.push(key);
        }
    }
    moved.sort_unstable();
    stale.sort_unstable();
    Ok(View {
        head,
        moved,
        stale,
        total,
    })
}

/// The players ahead of `key` at the view's block.
fn ahead(db: &Connection, v: &View, key: &Key) -> rusqlite::Result<usize> {
    let sql = "SELECT (SELECT count(*) FROM ranking WHERE crowns > :c AND +wrote <= :h) + (SELECT count(*) FROM ranking
                 WHERE crowns = :c AND (block, tx, idx, player_id) < (:b, :t, :i, :p) AND +wrote <= :h)";
    let (c, [b, t, i], p) = key;
    let indexed: i64 = db.prepare_cached(sql)?.query_row(
        named_params! {":c": -c, ":h": v.head, ":b": b, ":t": t, ":i": i, ":p": p},
        |r| r.get(0),
    )?;
    Ok(indexed as usize - below(&v.stale, key) + below(&v.moved, key))
}

/// `player`'s key at the view's block, if they have crowns then.
fn standing(db: &Connection, v: &View, player: &str) -> rusqlite::Result<Option<Key>> {
    if let Some(key) = v.moved.iter().find(|k| k.2 == player) {
        return Ok(Some(key.clone()));
    }
    let sql =
        "SELECT player_id, crowns, block, tx, idx, held, rolled FROM ranking WHERE player_id = ?1 AND +wrote <= ?2";
    Ok(db
        .prepare_cached(sql)?
        .query_row(params![player, v.head], row)
        .optional()?
        .map(|r| r.0))
}

/// An entry at place `at` (from 0): the place (1 first), the player, their count, their name (on chain, else their
/// Cartridge username).
fn entry(db: &Connection, v: &View, (at, (c, _, player)): (usize, &Key), names: Option<&Resolver>) -> Answer {
    let name = display_name(db, v.head, player, names)?;
    Ok(Obj::new()
        .raw("place", at + 1)
        .str("player_id", player)
        .raw("crowns", -c)
        .raw("name", name)
        .end())
}

/// The entries of `keys` at their places.
fn entries<'a>(
    db: &Connection,
    v: &View,
    keys: impl Iterator<Item = (usize, &'a Key)>,
    names: Option<&Resolver>,
) -> Answer {
    Ok(list(
        keys.map(|k| entry(db, v, k, names))
            .collect::<std::result::Result<Vec<_>, _>>()?,
    ))
}

/// `GET /v1/ranking/players?limit&offset`: a page, the players ranked, the next page's offset.
fn page(db: &Connection, v: &View, limit: usize, offset: usize, names: Option<&Resolver>) -> Answer {
    // An index row of the page is at most `moved` places before `offset` in the index, at most `stale` after it.
    let skip = offset.saturating_sub(v.moved.len());
    let wanted = limit + v.moved.len() + v.stale.len();
    let sql = "SELECT player_id, crowns, block, tx, idx, held, rolled FROM ranking WHERE +wrote <= ?1
               ORDER BY crowns DESC, block, tx, idx, player_id LIMIT ?2 OFFSET ?3";
    let rows: Vec<Key> = db
        .prepare_cached(sql)?
        .query_map(params![v.head, wanted as i64, skip as i64], |r| row(r).map(|r| r.0))?
        .collect::<rusqlite::Result<_>>()?;
    let mut placed = Vec::new();
    for (j, key) in rows.iter().enumerate() {
        if v.stale.binary_search(key).is_err() {
            placed.push((skip + j - below(&v.stale, key) + below(&v.moved, key), key));
        }
    }
    // A moved row before the rows read (some skipped), or after them (the page full), is off the page.
    for (n, key) in v.moved.iter().enumerate() {
        let before = below(&rows, key);
        if (before > 0 || skip == 0) && (before < rows.len() || rows.len() < wanted) {
            placed.push((skip + before - below(&v.stale, key) + n, key));
        }
    }
    placed.retain(|(at, _)| (offset..offset + limit).contains(at));
    placed.sort_unstable();
    let next = (placed.len() == limit && offset + limit < v.total).then_some(offset + limit);
    Ok(Obj::new()
        .raw("total", v.total)
        .raw("entries", entries(db, v, placed.into_iter(), names)?)
        .opt("next_offset", next)
        .end())
}

/// `GET /v1/ranking/players/{id}`: the player's entry (null without crowns at the served block), the players ranked.
fn place(db: &Connection, v: &View, player: &str, names: Option<&Resolver>) -> Answer {
    let entry = match standing(db, v, player)? {
        Some(key) => entry(db, v, (ahead(db, v, &key)?, &key), names)?,
        None => "null".into(),
    };
    Ok(Obj::new()
        .str("player_id", player)
        .raw("entry", entry)
        .raw("total", v.total)
        .end())
}

/// `GET /v1/ranking/among?players=`: the listed players with crowns at the served block, ranked among themselves.
fn among(db: &Connection, v: &View, players: &BTreeSet<String>, names: Option<&Resolver>) -> Answer {
    let mut keys = Vec::new();
    for player in players {
        keys.extend(standing(db, v, player)?);
    }
    keys.sort_unstable();
    Ok(Obj::new()
        .raw("entries", entries(db, v, keys.iter().enumerate(), names)?)
        .end())
}

fn read(f: impl FnOnce(&Connection, &View, Option<&Resolver>) -> Answer + Send + 'static) -> Read {
    Box::new(move |db, served, names| {
        let at = |n: u64| i64::try_from(n).unwrap_or(i64::MAX);
        f(db, &view(db, at(served.number), at(served.timestamp))?, names)
    })
}

/// The read of a ranking route (`parts`: the path split at `/`); None when there is none.
pub fn route(parts: &[&str], query: &str) -> std::result::Result<Option<Read>, BadRequest> {
    let none: &[&str] = &[];
    Ok(Some(match parts {
        ["", "v1", "ranking", "players"] => {
            let p = parameters(query, none, &["limit", "offset"])?;
            let limit = limit_of(p.get("limit").map(String::as_str))? as usize;
            let offset = p
                .get("offset")
                .map_or(Ok(0), |o| integer(Some(o), "offset", 0, OFFSET_MAX))? as usize;
            read(move |db, v, names| page(db, v, limit, offset, names))
        }
        ["", "v1", "ranking", "players", id] => {
            let player = player_id(id)?;
            parameters(query, none, none)?;
            read(move |db, v, names| place(db, v, &player, names))
        }
        ["", "v1", "ranking", "among"] => {
            let p = parameters(query, &["players"], none)?;
            let listed = p.get("players").map_or("", String::as_str).split(',');
            let players = listed.map(player_id).collect::<std::result::Result<BTreeSet<_>, _>>()?;
            if players.len() > AMONG_MAX {
                return Err(BadRequest(format!("players must list at most {AMONG_MAX} players")));
            }
            read(move |db, v, names| among(db, v, &players, names))
        }
        _ => return Ok(None),
    }))
}
