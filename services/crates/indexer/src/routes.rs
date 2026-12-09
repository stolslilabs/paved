//! The tournament, catalogue, definitions, names and game routes of the read API (the third part of #1226), ported from
//! `@paved/indexer`'s `server.ts` (`route`, every case but `players`) and `queries.ts`: `/v1/tournaments` (the list, one
//! tournament, its leaderboard), `/v1/packs`, `/v1/skins`, `/v1/definitions`, `/v1/names/{name}` and
//! `/v1/games/{contract}/{id}`. As in `players`, each parameter is checked in the TypeScript server's order, each read is
//! made as of the served block, and each body is written in the TypeScript query's key order.

use std::collections::HashMap;

use rusqlite::{Connection, OptionalExtension, Row, named_params, params};
use serde_json::Value;

use crate::api::{BadRequest, Failure, Read, integer, limit_of, parameters};
use crate::json::{Obj, decimal_sum, list};
use crate::names::Resolver;
use crate::player_name::name_key;
use crate::players::{
    BOARD, DAY, GAME_COLUMNS, GAME_FROM, MAX_TOURNAMENT_ID, U32_MAX, UNSETTLED_PAGE, board_entry, game_row, number,
    text,
};
use crate::queries::consistent;

type Result<T> = std::result::Result<T, Failure>;
type Checked<T> = std::result::Result<T, BadRequest>;

/// The largest leaderboard offset.
const OFFSET_MAX: u64 = 1 << 31;

const NONE: &[&str] = &[];

fn read(f: impl FnOnce(&Connection, i64) -> Result<String> + Send + 'static) -> Read {
    Box::new(move |db, served, _| f(db, i64::try_from(served.number).unwrap_or(i64::MAX)))
}

fn tournament_id(value: Option<&str>, name: &str) -> Checked<u64> {
    integer(value, name, 0, MAX_TOURNAMENT_ID)
}

fn get<'a>(p: &'a HashMap<String, String>, name: &str) -> Option<&'a str> {
    p.get(name).map(String::as_str)
}

/// The read of a route other than `/v1/head` and the player's (`parts`: the path split at `/`); None when there is none.
pub fn route(parts: &[&str], query: &str) -> Checked<Option<Read>> {
    let (a, b) = (parts.get(3).copied(), parts.get(4).copied());
    Ok(Some(match (parts.get(2).copied(), parts.len()) {
        (Some("names"), 4) => {
            let name =
                decode(a.unwrap_or_default()).ok_or_else(|| BadRequest("name is not percent-encoded UTF-8".into()))?;
            if name_key(&name).is_none() {
                return Err(BadRequest(
                    "name must be a player name: 3 to 15 characters, single spaces or hyphens between words".into(),
                ));
            }
            parameters(query, NONE, NONE)?;
            read(move |db, head| name_holder(db, head, &name))
        }
        (Some("tournaments"), _) if a == Some("") => return Ok(None),
        (Some("tournaments"), 3) => {
            let p = parameters(query, NONE, &["limit", "before"])?;
            let limit = limit_of(get(&p, "limit"))?;
            let before = get(&p, "before")
                .map(|b| tournament_id(Some(b), "before"))
                .transpose()?;
            read(move |db, head| tournaments(db, head, limit, before))
        }
        (Some("tournaments"), 4) => {
            let id = tournament_id(a, "id")?;
            parameters(query, NONE, NONE)?;
            read(move |db, head| {
                Ok(Obj::new()
                    .raw("tournament", tournament(db, head, id)?.end())
                    .raw("economy", day_economy(db, head, id)?)
                    .end())
            })
        }
        (Some("tournaments"), 5) if b == Some("leaderboard") => {
            let id = tournament_id(a, "id")?;
            let p = parameters(query, NONE, &["limit", "offset"])?;
            let limit = limit_of(get(&p, "limit"))?;
            let offset = get(&p, "offset").map_or(Ok(0), |o| integer(Some(o), "offset", 0, OFFSET_MAX))?;
            Box::new(move |db, served, names| {
                leaderboard(
                    db,
                    i64::try_from(served.number).unwrap_or(i64::MAX),
                    id,
                    limit,
                    offset,
                    names,
                )
            })
        }
        (Some("packs"), 3) => {
            parameters(query, NONE, NONE)?;
            read(|db, head| Ok(Obj::new().raw("packs", packs(db, head)?).end()))
        }
        (Some("skins"), 3) => {
            let p = parameters(query, NONE, &["theme"])?;
            let theme = get(&p, "theme")
                .map(|t| integer(Some(t), "theme", 1, 255))
                .transpose()?;
            read(move |db, head| {
                Ok(Obj::new()
                    .opt("theme", theme)
                    .raw("prices", skin_prices(db, head, theme)?)
                    .end())
            })
        }
        (Some("definitions"), 3) => {
            parameters(query, NONE, NONE)?;
            read(definitions)
        }
        (Some("games"), 5) => {
            // The on-chain Tutorial's games are dropped (D-21): Challenge is the only game contract.
            if a != Some("challenge") {
                return Err(BadRequest("contract must be challenge".into()));
            }
            let id = integer(b, "game_id", 1, U32_MAX)?;
            parameters(query, NONE, NONE)?;
            read(move |db, head| game(db, head, id))
        }
        _ => return Ok(None),
    }))
}

/// A path segment as `decodeURIComponent` reads it: every `%` starts two hex digits, and the bytes are UTF-8.
fn decode(segment: &str) -> Option<String> {
    let bytes = segment.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let hex = segment.get(i + 1..i + 3)?;
            if !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
                return None;
            }
            out.push(u8::from_str_radix(hex, 16).ok()?);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

// --- the reads ----------------------------------------------------------------------------------------

/// The summary of a tournament (its key order, `games_finished` last but for the players and the best score); zeros
/// for a day with no game. Id 0 is no tournament.
struct Tournament {
    id: i64,
    spawned: i64,
    finished: i64,
    players: i64,
    best: i64,
}

impl Tournament {
    fn obj(&self, finished: bool) -> Obj {
        let summary = Obj::new()
            .raw("id", self.id)
            .raw("start_time", self.id * DAY as i64)
            .raw("end_time", (self.id + 1) * DAY as i64)
            .raw("games_spawned", self.spawned);
        let summary = if finished {
            summary.raw("games_finished", self.finished)
        } else {
            summary
        };
        summary.raw("players", self.players).raw("best_score", self.best)
    }

    fn end(&self) -> String {
        self.obj(true).end()
    }
}

fn tournament(db: &Connection, head: i64, id: u64) -> Result<Tournament> {
    let id = id as i64;
    if id == 0 {
        return Ok(Tournament {
            id,
            spawned: 0,
            finished: 0,
            players: 0,
            best: 0,
        });
    }
    let spawned = db
        .prepare_cached(
            "SELECT count(*) FROM games WHERE contract = 'challenge' AND spawn_day = ? AND spawned_block <= ?",
        )?
        .query_row(params![id, head], |row| row.get(0))?;
    let (finished, players, best) = db
        .prepare_cached(
            "SELECT count(*), count(DISTINCT player_id), coalesce(max(score), 0)
             FROM games WHERE over = 1 AND day_id = ? AND over_block <= ?",
        )?
        .query_row(params![id, head], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))?;
    Ok(Tournament {
        id,
        spawned,
        finished,
        players,
        best,
    })
}

/// Tournaments with at least one game spawned, newest first, strictly below `before`; `next` when more remain.
fn tournaments(db: &Connection, head: i64, limit: u64, before: Option<u64>) -> Result<String> {
    let ids: Vec<i64> = db
        .prepare_cached(
            "SELECT spawn_day AS id FROM games
             WHERE contract = 'challenge' AND spawn_day > 0 AND spawned_block <= :h
               AND (:before IS NULL OR spawn_day < :before)
             GROUP BY spawn_day ORDER BY spawn_day DESC LIMIT :n",
        )?
        .query_map(
            named_params! {":h": head, ":before": before.map(|b| b as i64), ":n": limit as i64 + 1},
            |row| row.get(0),
        )?
        .collect::<rusqlite::Result<_>>()?;
    let page = &ids[..ids.len().min(limit as usize)];
    let summaries = page
        .iter()
        .map(|id| Ok(tournament(db, head, *id as u64)?.obj(false).end()))
        .collect::<Result<Vec<_>>>()?;
    let next = (ids.len() as u64 > limit).then(|| page.last()).flatten();
    Ok(Obj::new().raw("tournaments", list(summaries)).opt("next", next).end())
}

/// Economy's figures of a UTC day (the tournament id): its paid games, its unsettled ones, and its close.
fn day_economy(db: &Connection, head: i64, day: u64) -> Result<String> {
    let at = |block: Option<i64>| block.is_some_and(|block| block <= head);
    let games: Vec<(i64, bool, bool, String)> = db
        .prepare_cached(
            "SELECT game_id, recorded_block, settled_block, reward FROM purchases
             WHERE day = :d AND purchased_block <= :h ORDER BY game_id",
        )?
        .query_map(named_params! {":d": day as i64, ":h": head}, |row| {
            Ok((row.get(0)?, at(row.get(1)?), at(row.get(2)?), text(row, "reward")?))
        })?
        .collect::<rusqlite::Result<_>>()?;
    let recorded: Vec<_> = games.iter().filter(|(_, recorded, _, _)| *recorded).collect();
    let settled: Vec<&str> = recorded
        .iter()
        .filter(|(_, _, settled, _)| *settled)
        .map(|(_, _, _, reward)| reward.as_str())
        .collect();
    let unsettled: Vec<String> = recorded
        .iter()
        .filter(|(_, _, settled, _)| !settled)
        .map(|(id, _, _, _)| id.to_string())
        .collect();
    let closed: Option<[i64; 5]> = db
        .prepare_cached(
            "SELECT mean, weight, prior, ema_after, closed_time FROM economy_days WHERE day = ? AND closed_block <= ?",
        )?
        .query_row(params![day as i64, head], |row| {
            Ok([row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?, row.get(4)?])
        })
        .optional()?;
    let of = |n: usize| closed.map(|c| c[n]);
    Ok(Obj::new()
        .raw("games_purchased", games.len())
        .raw("games_recorded", recorded.len())
        .raw("games_settled", settled.len())
        .raw("unsettled", list(unsettled.iter().take(UNSETTLED_PAGE as usize)))
        .raw("unsettled_count", unsettled.len())
        .str("rewards", &decimal_sum(settled)?)
        .raw("closed", closed.is_some())
        .opt("mean", of(0))
        .opt("weight", of(1))
        .opt("prior", of(2))
        .opt("ema_after", of(3))
        .opt("closed_at", of(4))
        .end())
}

/// A page of a tournament's leaderboard (each entry with its name: on chain, else its Cartridge username), the number of
/// players ranked and the next page's offset.
fn leaderboard(
    db: &Connection,
    head: i64,
    id: u64,
    limit: u64,
    offset: u64,
    names: Option<&Resolver>,
) -> Result<String> {
    let mut entries = Vec::new();
    if id != 0 {
        let mut statement = db.prepare_cached(BOARD)?;
        let mut rows = statement.query(named_params! {
            ":t": id as i64, ":h": head, ":p": None::<String>, ":limit": limit as i64, ":offset": offset as i64,
        })?;
        while let Some(row) = rows.next()? {
            entries.push(board_entry(db, head, row, names)?);
        }
    }
    let total = tournament(db, head, id)?.players;
    let next = offset + entries.len() as u64;
    let id = id as i64;
    Ok(Obj::new()
        .raw("tournament_id", id)
        .raw("start_time", id * DAY as i64)
        .raw("end_time", (id + 1) * DAY as i64)
        .raw("total", total)
        .raw("entries", list(&entries))
        .opt(
            "next_offset",
            (entries.len() as u64 == limit && (next as i64) < total).then_some(next),
        )
        .end())
}

/// The packs at `head`: the last `PackSet` of each id, ascending.
fn packs(db: &Connection, head: i64) -> Result<String> {
    let rows: Vec<String> = db
        .prepare_cached(
            "SELECT k.pack_id, k.cobbles, k.price, k.active FROM packs k
             WHERE k.block <= :h AND NOT EXISTS (
               SELECT 1 FROM packs n WHERE n.pack_id = k.pack_id AND n.block <= :h
                 AND (n.block, n.tx, n.idx) > (k.block, k.tx, k.idx))
             ORDER BY k.pack_id",
        )?
        .query_map(named_params! {":h": head}, |row| {
            Ok(Obj::new()
                .raw("pack_id", number(row, "pack_id")?)
                .raw("cobbles", number(row, "cobbles")?)
                .str("price", &text(row, "price")?)
                .raw("active", row.get::<_, Option<i64>>("active")? == Some(1))
                .end())
        })?
        .collect::<rusqlite::Result<_>>()?;
    Ok(list(rows))
}

/// The skin prices at `head` (the last `SkinPriced` of each theme and plan), ascending; one theme if given.
fn skin_prices(db: &Connection, head: i64, theme: Option<u64>) -> Result<String> {
    let rows: Vec<String> = db
        .prepare_cached(
            "SELECT k.theme, k.plan, k.cobbles FROM skin_prices k
             WHERE k.block <= :h AND (:t IS NULL OR k.theme = :t) AND NOT EXISTS (
               SELECT 1 FROM skin_prices n WHERE n.theme = k.theme AND n.plan = k.plan AND n.block <= :h
                 AND (n.block, n.tx, n.idx) > (k.block, k.tx, k.idx))
             ORDER BY k.theme, k.plan",
        )?
        .query_map(named_params! {":h": head, ":t": theme.map(|t| t as i64)}, |row| {
            Ok(Obj::new()
                .raw("theme", number(row, "theme")?)
                .raw("plan", number(row, "plan")?)
                .raw("cobbles", number(row, "cobbles")?)
                .end())
        })?
        .collect::<rusqlite::Result<_>>()?;
    Ok(list(rows))
}

/// The last `QuestCobblesSet` or `AchievementCobblesSet` of an id at `head`: `(cobbles, kind)`, zeros when none.
fn cobble_amount(db: &Connection, head: i64, subject: &str, id: i64) -> Result<(i64, i64)> {
    Ok(db
        .prepare_cached(
            "SELECT cobbles, kind FROM cobble_amounts WHERE subject = ? AND id = ? AND block <= ?
             ORDER BY block DESC, tx DESC, idx DESC LIMIT 1",
        )?
        .query_row(params![subject, id, head], |row| Ok((row.get(0)?, row.get(1)?)))
        .optional()?
        .unwrap_or_default())
}

/// A definition's tasks as the API names them: `[{task_id, total}]`, the values as stored.
fn task_targets(tasks: &str) -> Result<String> {
    let tasks: Value = serde_json::from_str(tasks)?;
    let tasks = tasks.as_array().map(Vec::as_slice).unwrap_or_default();
    Ok(list(tasks.iter().map(|task| {
        Obj::new()
            .raw("task_id", &task["taskId"])
            .raw("total", &task["total"])
            .end()
    })))
}

/// The time of a retirement at or below `head`, else None.
fn retired_at(row: &Row, head: i64) -> rusqlite::Result<Option<i64>> {
    Ok(match row.get::<_, Option<i64>>("retired_block")? {
        Some(block) if block <= head => Some(number(row, "retired_time")?),
        _ => None,
    })
}

/// The quest and achievement definitions defined at `head` with consistent tasks, by id; a retirement above `head` has
/// not happened yet.
fn definitions(db: &Connection, head: i64) -> Result<String> {
    let mut quests = Vec::new();
    let mut statement = db.prepare_cached("SELECT * FROM quests WHERE def_block <= ? ORDER BY quest_id")?;
    let mut rows = statement.query([head])?;
    while let Some(row) = rows.next()? {
        let tasks = text(row, "tasks")?;
        if !consistent(&tasks)? {
            continue;
        }
        let id = number(row, "quest_id")?;
        let (cobbles, kind) = cobble_amount(db, head, "quest", id)?;
        let retired = retired_at(row, head)?;
        let conditions: Value = serde_json::from_str(&text(row, "conditions")?)?;
        quests.push(
            Obj::new()
                .raw("quest_id", id)
                .raw("start_time", number(row, "start_time")?)
                .raw("end_time", number(row, "end_time")?)
                .raw("duration", number(row, "duration")?)
                .raw("interval", number(row, "period")?)
                .raw("tasks", task_targets(&tasks)?)
                .raw("conditions", conditions)
                .raw("defined_at", number(row, "def_time")?)
                .raw("retired", retired.is_some())
                .opt("retired_at", retired)
                .raw("cobbles", cobbles)
                .opt_str(
                    "cobbles_kind",
                    (cobbles != 0).then_some(if kind == 2 { "weekly" } else { "daily" }),
                )
                .end(),
        );
    }
    let mut achievements = Vec::new();
    let mut statement = db.prepare_cached("SELECT * FROM achievements WHERE def_block <= ? ORDER BY achievement_id")?;
    let mut rows = statement.query([head])?;
    while let Some(row) = rows.next()? {
        let tasks = text(row, "tasks")?;
        if !consistent(&tasks)? {
            continue;
        }
        let id = number(row, "achievement_id")?;
        let retired = retired_at(row, head)?;
        achievements.push(
            Obj::new()
                .raw("achievement_id", id)
                .raw("start_time", number(row, "start_time")?)
                .raw("end_time", number(row, "end_time")?)
                .raw("tasks", task_targets(&tasks)?)
                .raw("points", number(row, "points")?)
                .raw("defined_at", number(row, "def_time")?)
                .raw("retired", retired.is_some())
                .opt("retired_at", retired)
                .raw("cobbles", cobble_amount(db, head, "achievement", id)?.0)
                .end(),
        );
    }
    Ok(Obj::new()
        .raw("quests", list(quests))
        .raw("achievements", list(achievements))
        .end())
}

/// Who holds `name` at `head`, whatever its case: the player whose latest name on chain has its key, else a player of
/// the names cache whose Cartridge username has it and who set no name on chain.
fn name_holder(db: &Connection, head: i64, name: &str) -> Result<String> {
    let answer = |player: Option<String>, source: Option<&str>| {
        Obj::new()
            .str("name", name)
            .opt_str("player_id", player.as_deref())
            .opt_str("source", source)
            .end()
    };
    let Some(key) = name_key(name) else {
        return Ok(answer(None, None));
    };
    let chain: Option<String> = db
        .prepare_cached(
            "SELECT r.player_id FROM renames r
             WHERE r.name_key = :k AND r.block <= :h
               AND NOT EXISTS (
                 SELECT 1 FROM renames l WHERE l.player_id = r.player_id AND l.block <= :h
                   AND (l.block, l.tx, l.idx) > (r.block, r.tx, r.idx)
               )
             LIMIT 1",
        )?
        .query_row(named_params! {":k": key, ":h": head}, |row| row.get(0))
        .optional()?;
    if chain.is_some() {
        return Ok(answer(chain, Some("chain")));
    }
    let cartridge: Option<String> = db
        .prepare_cached(
            "SELECT n.address FROM names n
             WHERE n.name IS NOT NULL AND lower(n.name) = lower(:k)
               AND NOT EXISTS (SELECT 1 FROM renames r WHERE r.player_id = n.address AND r.block <= :h)
             ORDER BY n.address LIMIT 1",
        )?
        .query_row(named_params! {":k": key, ":h": head}, |row| row.get(0))
        .optional()?;
    let source = cartridge.is_some().then_some("cartridge");
    Ok(answer(cartridge, source))
}

/// Challenge game `id` at `head`; 404 when there is none.
fn game(db: &Connection, head: i64, id: u64) -> Result<String> {
    let found = db
        .prepare_cached(&format!(
            "SELECT {GAME_COLUMNS} FROM {GAME_FROM} WHERE g.contract = 'challenge' AND g.game_id = :id AND g.spawned_block <= :h"
        ))?
        .query_row(named_params! {":id": id as i64, ":h": head}, |row| game_row(row, head))
        .optional()?;
    let (game, _) = found.ok_or(Failure::NotFound("game not found"))?;
    Ok(Obj::new().raw("game", game).end())
}

#[cfg(test)]
mod tests {
    use super::decode;

    #[test]
    fn a_name_is_decoded_as_decode_uri_component_decodes_it() {
        assert_eq!(decode("Ada%20Lov").as_deref(), Some("Ada Lov"));
        assert_eq!(decode("%C3%A9t%C3%A9").as_deref(), Some("été"));
        assert_eq!(decode("%2F").as_deref(), Some("/"));
        assert_eq!(decode("%zz"), None);
        assert_eq!(decode("a%"), None);
        assert_eq!(decode("%C3"), None);
        assert_eq!(decode("%ED%A0%80"), None); // a surrogate's encoding
    }
}
