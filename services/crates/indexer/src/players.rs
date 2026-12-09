//! The player's routes of the read API (the second part of #1226), ported from `@paved/indexer`'s `server.ts` (`route`,
//! case `players`) and `queries.ts`: `/v1/players/{id}` and its sub-routes. Each parameter is checked in the TypeScript
//! server's order (the first error is the one answered); each read is made as of the served block and written in the
//! TypeScript query's key order (`json`).
//!
//! A player row (`player`, `entry`) carries `name`, the player's latest name on chain at the served block. The TypeScript
//! server adds it after its answer cache, beside the Cartridge names this server does not read yet (the third part of
//! #1226 wires the names); the chain's names are the served block's, as the cache is, so it is read with the rows here.

use rusqlite::types::Value as Sql;
use rusqlite::{Connection, OptionalExtension, Row, named_params, params};

use crate::api::{BadRequest, Failure, Read, integer, js_number, limit_of, parameters};
use crate::json::{Obj, decimal_sum, is_zero_felt, list, string};
use crate::names::Resolver;
use crate::quests::{self, PODIUM_TASK, Report, Schedule};

pub(crate) const DAY: u64 = 86_400;
/// The largest tournament id (a day): its end is the largest exact JavaScript integer.
pub const MAX_TOURNAMENT_ID: u64 = ((1 << 53) - 1) / DAY - 1;
pub(crate) const U32_MAX: u64 = u32::MAX as u64;
/// The unsettled games listed at most (`unsettled_count` is the whole count).
pub(crate) const UNSETTLED_PAGE: i64 = 100;
/// The zero price of a game spawned by a credit.
const FREE_PRICE: &str = "0x0000000000000000000000000000000000000000000000000000000000000000";
/// The field prime, as 64 hex digits.
const PRIME: &str = "0800000000000011000000000000000000000000000000000000000000000001";

type Result<T> = std::result::Result<T, Failure>;

/// A player id: `0x` and 64 hex digits, a felt; returned lowercase.
pub(crate) fn player_id(value: &str) -> std::result::Result<String, BadRequest> {
    let digits = value
        .strip_prefix("0x")
        .filter(|d| d.len() == 64 && d.bytes().all(|b| b.is_ascii_hexdigit()));
    let Some(digits) = digits else {
        return Err(BadRequest("player_id must be 0x and 64 hex digits".into()));
    };
    let digits = digits.to_ascii_lowercase();
    if digits.as_str() >= PRIME {
        return Err(BadRequest("player_id is not a felt".into()));
    }
    Ok(format!("0x{digits}"))
}

/// A cursor `<a>:<b>:<c>`: three whole numbers without leading zeros, of at most `widths` digits each.
fn cursor(value: &str, widths: [usize; 3]) -> Option<[u64; 3]> {
    let parts: Vec<&str> = value.split(':').collect();
    let [a, b, c] = parts.as_slice() else { return None };
    let mut out = [0; 3];
    for (n, (part, width)) in [a, b, c].into_iter().zip(widths).enumerate() {
        let whole =
            *part == "0" || (part.len() <= width && !part.starts_with('0') && part.bytes().all(|d| d.is_ascii_digit()));
        if !whole || part.is_empty() {
            return None;
        }
        out[n] = js_number(part);
    }
    Some(out)
}

/// The `before` of a player's pack purchases or Vault claims: `<block>:<tx>:<idx>`.
fn position(value: Option<&str>) -> std::result::Result<Option<[u64; 3]>, BadRequest> {
    value
        .map(|v| cursor(v, [16, 10, 10]).ok_or_else(|| BadRequest("before must be <block>:<tx>:<idx>".into())))
        .transpose()
}

/// The cursor of the games list: `<start_time>:challenge:<game_id>`, the id from 1 to a u32's largest.
fn games_cursor(value: Option<&str>) -> std::result::Result<Option<[u64; 2]>, BadRequest> {
    let Some(value) = value else { return Ok(None) };
    let refused = || BadRequest("before must be <start_time>:<contract>:<game_id>".into());
    let (start, id) = value
        .split_once(":challenge:")
        .and_then(|(start, id)| Some((cursor(&format!("{start}:0:0"), [16, 1, 1])?[0], id)))
        .ok_or_else(refused)?;
    let id = cursor(&format!("0:0:{id}"), [1, 1, 10])
        .map(|[_, _, id]| id)
        .filter(|id| (1..=U32_MAX).contains(id));
    id.map(|id| Some([start, id])).ok_or_else(refused)
}

/// A player's read: the connection, the served block, the player, the served block's time, the names' resolver.
type PlayerRead = dyn FnOnce(&Connection, i64, &str, i64, Option<&Resolver>) -> Result<String> + Send;

fn read(
    f: impl FnOnce(&Connection, i64, &str, i64, Option<&Resolver>) -> Result<String> + Send + 'static,
    player: String,
) -> Read {
    let f: Box<PlayerRead> = Box::new(f);
    Box::new(move |db, served, names| {
        let head = i64::try_from(served.number).unwrap_or(i64::MAX);
        let timestamp = i64::try_from(served.timestamp).unwrap_or(i64::MAX);
        f(db, head, &player, timestamp, names)
    })
}

/// The read of a player's route (`parts`: the path split at `/`, `["", "v1", "players", ...]`); None when there is none.
pub fn route(parts: &[&str], query: &str) -> std::result::Result<Option<Read>, BadRequest> {
    let a = match parts.get(3) {
        None | Some(&"") => return Ok(None),
        Some(a) => *a,
    };
    let (b, c) = (parts.get(4).copied(), parts.get(5).copied());
    let none: &[&str] = &[];
    let day = |p: &std::collections::HashMap<String, String>| {
        p.get("day")
            .map(|d| integer(Some(d), "day", 0, MAX_TOURNAMENT_ID))
            .transpose()
    };
    Ok(Some(match (parts.len(), b, c) {
        (4, _, _) => {
            let player = player_id(a)?;
            parameters(query, none, none)?;
            read(
                |db, head, player, _, names| player_answer(db, head, player, names),
                player,
            )
        }
        (5, Some("quests"), _) => {
            let player = player_id(a)?;
            let day = day(&parameters(query, none, &["day"])?)?;
            read(
                move |db, head, player, now, _| {
                    player_quests(db, head, player, day.map_or(now.div_euclid(DAY as i64), |d| d as i64))
                },
                player,
            )
        }
        (5, Some("cobbles"), _) => {
            let player = player_id(a)?;
            parameters(query, none, none)?;
            read(|db, head, player, _, _| player_cobbles(db, head, player), player)
        }
        (5, Some("skins"), _) => {
            let player = player_id(a)?;
            parameters(query, none, none)?;
            read(|db, head, player, _, _| player_skins(db, head, player), player)
        }
        (5, Some("packs"), _) => {
            let player = player_id(a)?;
            let p = parameters(query, none, &["limit", "before"])?;
            let limit = limit_of(p.get("limit").map(String::as_str))?;
            let before = position(p.get("before").map(String::as_str))?;
            read(
                move |db, head, player, _, _| player_packs(db, head, player, limit, before),
                player,
            )
        }
        (5, Some(side @ ("attacks" | "defences")), _) => {
            let player = player_id(a)?;
            let p = parameters(query, none, &["limit"])?;
            let limit = limit_of(p.get("limit").map(String::as_str))?;
            let side = if side == "attacks" { "attacker" } else { "defender" };
            read(
                move |db, head, player, _, _| player_attacks(db, head, player, side, limit),
                player,
            )
        }
        (5, Some("estate"), _) => {
            let player = player_id(a)?;
            parameters(query, none, none)?;
            read(|db, head, player, _, _| crate::estate::answer(db, head, player), player)
        }
        (5, Some("guild"), _) => {
            let player = player_id(a)?;
            parameters(query, none, none)?;
            read(
                |db, head, player, _, _| crate::guild_routes::player_guild(db, head, player),
                player,
            )
        }
        (5, Some("chests"), _) => {
            let player = player_id(a)?;
            parameters(query, none, none)?;
            read(
                |db, head, player, now, _| crate::chests::answer(db, head, player, now),
                player,
            )
        }
        (5, Some("shop"), _) => {
            let player = player_id(a)?;
            let day = day(&parameters(query, none, &["day"])?)?;
            read(
                move |db, head, player, now, _| {
                    crate::shop::answer(db, head, player, day.map_or(now.div_euclid(DAY as i64), |d| d as i64))
                },
                player,
            )
        }
        (5, Some("attack"), _) => {
            let player = player_id(a)?;
            parameters(query, none, none)?;
            read(
                |db, head, player, _, _| crate::attacks::answer(db, head, player),
                player,
            )
        }
        (7, Some("attacks"), Some(id)) if parts.get(6) == Some(&"moves") => {
            let player = player_id(a)?;
            let id = integer(Some(id), "id", 0, U32_MAX)?;
            parameters(query, none, none)?;
            read(
                move |db, head, player, _, _| crate::attacks::moves(db, head, player, id),
                player,
            )
        }
        (5, Some("village"), _) => {
            let player = player_id(a)?;
            parameters(query, none, none)?;
            read(
                |db, head, player, _, _| crate::village::answer(db, head, player),
                player,
            )
        }
        (5, Some("referrals"), _) => {
            let player = player_id(a)?;
            parameters(query, none, none)?;
            read(|db, head, player, _, _| player_referrals(db, head, player), player)
        }
        (5, Some("claims"), _) => {
            let player = player_id(a)?;
            let day = day(&parameters(query, none, &["day"])?)?;
            read(
                move |db, head, player, now, _| {
                    player_claims(db, head, player, day.map_or(now.div_euclid(DAY as i64), |d| d as i64))
                },
                player,
            )
        }
        (6, Some("vault"), Some("claims")) => {
            let player = player_id(a)?;
            let p = parameters(query, none, &["limit", "before"])?;
            let limit = limit_of(p.get("limit").map(String::as_str))?;
            let before = position(p.get("before").map(String::as_str))?;
            read(
                move |db, head, player, _, _| player_vault_claims(db, head, player, limit, before),
                player,
            )
        }
        (5, Some("achievements"), _) => {
            let player = player_id(a)?;
            parameters(query, none, none)?;
            read(|db, head, player, _, _| player_achievements(db, head, player), player)
        }
        (5, Some("games"), _) => {
            let player = player_id(a)?;
            let p = parameters(query, none, &["contract", "limit", "before"])?;
            // The on-chain Tutorial's games are dropped (D-21): Challenge is the only game contract.
            let contract = p.contains_key("contract");
            if p.get("contract").is_some_and(|c| c != "challenge") {
                return Err(BadRequest("contract must be challenge".into()));
            }
            let limit = limit_of(p.get("limit").map(String::as_str))?;
            let before = games_cursor(p.get("before").map(String::as_str))?;
            read(
                move |db, head, player, _, _| games(db, head, player, contract.then_some("challenge"), limit, before),
                player,
            )
        }
        (6, Some("attacks"), Some(id)) => {
            let player = player_id(a)?;
            let id = integer(Some(id), "id", 0, U32_MAX)?;
            parameters(query, none, none)?;
            read(
                move |db, head, player, _, _| player_attack(db, head, player, id),
                player,
            )
        }
        (6, Some("tournaments"), Some(id)) => {
            let player = player_id(a)?;
            let id = integer(Some(id), "id", 0, MAX_TOURNAMENT_ID)?;
            parameters(query, none, none)?;
            read(
                move |db, head, player, _, names| tournament_entry(db, head, player, id, names),
                player,
            )
        }
        _ => return Ok(None),
    }))
}

// --- the reads ----------------------------------------------------------------------------------------

fn count(db: &Connection, sql: &str, player: &str, head: i64) -> Result<i64> {
    Ok(db
        .prepare_cached(sql)?
        .query_row(params![player, head], |row| row.get(0))?)
}

/// The player's name as a JSON value: its latest name on chain at `head`, which wins, else its Cartridge username from
/// the names' cache (looked up in the background when unknown or stale), else null; always null without a resolver for a
/// player with no name on chain.
pub(crate) fn display_name(db: &Connection, head: i64, player: &str, names: Option<&Resolver>) -> Result<String> {
    let mut name: Option<String> = db
        .prepare_cached("SELECT name FROM renames WHERE player_id = ? AND block <= ? ORDER BY block DESC, tx DESC, idx DESC LIMIT 1")?
        .query_row(params![player, head], |row| row.get(0))
        .optional()?;
    if name.is_none()
        && let Some(names) = names
    {
        name = names.read(db, player)?;
    }
    Ok(name.map_or_else(|| "null".into(), |name| string(&name)))
}

/// `GET /v1/players/{id}`: the player, its stats and its unsettled games; all null for a player the indexer does not know.
fn player_answer(db: &Connection, head: i64, player: &str, names: Option<&Resolver>) -> Result<String> {
    let created: Option<i64> = db
        .prepare_cached("SELECT created_time FROM players WHERE player_id = ? AND created_block <= ?")?
        .query_row(params![player, head], |row| row.get(0))
        .optional()?;
    let Some(created) = created else {
        return Ok(Obj::new()
            .raw("player", "null")
            .raw("stats", "null")
            .raw("unsettled", "null")
            .raw("unsettled_count", "null")
            .end());
    };
    let rewards: Vec<String> = db
        .prepare_cached("SELECT reward FROM purchases WHERE player_id = ? AND settled_block <= ?")?
        .query_map(params![player, head], |row| row.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    let best: Option<i64> = db
        .prepare_cached(
            "SELECT max(score) AS best FROM games WHERE player_id = ? AND contract = 'challenge' AND over = 1 AND over_block <= ?",
        )?
        .query_row(params![player, head], |row| row.get(0))?;
    let stats = Obj::new()
        .raw("challenge_games", count(db, "SELECT count(*) FROM games WHERE player_id = ? AND contract = 'challenge' AND spawned_block <= ?", player, head)?)
        .raw(
            "challenge_finished",
            count(db, "SELECT count(*) FROM games WHERE player_id = ? AND contract = 'challenge' AND over = 1 AND over_block <= ?", player, head)?,
        )
        .raw("best_score", best.unwrap_or(0))
        .raw("paid_games", count(db, "SELECT count(*) FROM purchases WHERE player_id = ? AND purchased_block <= ?", player, head)?)
        .raw("settled_games", rewards.len())
        .str("rewards", &decimal_sum(rewards.iter().map(String::as_str))?)
        .end();
    const UNSETTLED: &str = "player_id = :p AND recorded_block <= :h AND (settled_block IS NULL OR settled_block > :h)";
    let unsettled_count: i64 = db
        .prepare_cached(&format!("SELECT count(*) FROM purchases WHERE {UNSETTLED}"))?
        .query_row(named_params! {":p": player, ":h": head}, |row| row.get(0))?;
    let unsettled: Vec<String> = db
        .prepare_cached(&format!(
            "SELECT game_id, day, expired FROM purchases WHERE {UNSETTLED} ORDER BY game_id LIMIT :page"
        ))?
        .query_map(
            named_params! {":p": player, ":h": head, ":page": UNSETTLED_PAGE},
            |row| {
                Ok(Obj::new()
                    .raw("game_id", row.get::<_, i64>(0)?)
                    .raw("day", row.get::<_, i64>(1)?)
                    .raw("expired", row.get::<_, Option<i64>>(2)? == Some(1))
                    .end())
            },
        )?
        .collect::<rusqlite::Result<_>>()?;
    let found = Obj::new()
        .str("player_id", player)
        .raw("created", created)
        .raw("name", display_name(db, head, player, names)?)
        .end();
    Ok(Obj::new()
        .raw("player", found)
        .raw("stats", stats)
        .raw("unsettled", list(unsettled))
        .raw("unsettled_count", unsettled_count)
        .end())
}

/// A game row and its purchase (`p_` columns), as the API serves it at `head`.
pub(crate) const GAME_COLUMNS: &str =
    "g.contract, g.game_id, g.player_id, g.mode, g.spawn_day, g.start_time, g.over, g.score,
  g.day_id, g.end_time, g.over_block, g.token_id, g.price,
  p.day AS p_day, p.stake AS p_stake, p.price AS p_price, p.referrer AS p_referrer, p.referral AS p_referral,
  p.burned AS p_burned, p.factor AS p_factor, p.reference AS p_reference, p.purchased_time AS p_time,
  p.purchased_block AS p_block, p.expired AS p_expired, p.recorded_block AS p_recorded, p.threshold AS p_threshold,
  p.reward AS p_reward, p.settled_block AS p_settled";
pub(crate) const GAME_FROM: &str = "games g LEFT JOIN purchases p
  ON g.contract = 'challenge' AND p.game_id = g.game_id AND p.purchased_block <= :h";

/// `Number(value)` of a nullable integer column: null is 0.
pub(crate) fn number(row: &Row, column: &str) -> rusqlite::Result<i64> {
    Ok(row.get::<_, Option<i64>>(column)?.unwrap_or(0))
}

pub(crate) fn text(row: &Row, column: &str) -> rusqlite::Result<String> {
    Ok(match row.get::<_, Sql>(column)? {
        Sql::Text(text) => text,
        Sql::Integer(n) => n.to_string(),
        Sql::Null => "null".into(),
        other => format!("{other:?}"),
    })
}

/// Whether a block column is set and at or below `head`.
fn at(row: &Row, column: &str, head: i64) -> rusqlite::Result<bool> {
    Ok(row.get::<_, Option<i64>>(column)?.is_some_and(|block| block <= head))
}

/// `{felt or null}`: a referrer, null when zero.
fn referrer(value: &str) -> String {
    if is_zero_felt(value) {
        "null".into()
    } else {
        string(value)
    }
}

pub(crate) fn game_row(row: &Row, head: i64) -> rusqlite::Result<(String, [String; 3])> {
    let over = number(row, "over")? == 1 && number(row, "over_block")? <= head;
    let economy = if row.get::<_, Option<i64>>("p_block")?.is_none() {
        "null".into()
    } else {
        let recorded = at(row, "p_recorded", head)?;
        let settled = at(row, "p_settled", head)?;
        Obj::new()
            .raw("day", number(row, "p_day")?)
            .raw("stake", number(row, "p_stake")?)
            .str("price", &text(row, "p_price")?)
            .raw("referrer", referrer(&text(row, "p_referrer")?))
            .str("referral", &text(row, "p_referral")?)
            .str("burned", &text(row, "p_burned")?)
            .raw("factor", number(row, "p_factor")?)
            .str("reference", &text(row, "p_reference")?)
            .raw("purchased_at", number(row, "p_time")?)
            .raw("recorded", recorded)
            .raw("expired", recorded && number(row, "p_expired")? == 1)
            .raw("settled", settled)
            .opt("threshold", settled.then(|| number(row, "p_threshold")).transpose()?)
            .opt(
                "reward",
                settled.then(|| text(row, "p_reward").map(|r| string(&r))).transpose()?,
            )
            .end()
    };
    let (contract, id, start) = (
        text(row, "contract")?,
        number(row, "game_id")?,
        number(row, "start_time")?,
    );
    let body = Obj::new()
        .str("contract", &contract)
        .raw("game_id", id)
        .str("player_id", &text(row, "player_id")?)
        .raw("mode", number(row, "mode")?)
        .raw("start_time", start)
        .raw("day_id", number(row, "spawn_day")?)
        .raw("over", over)
        .opt("score", over.then(|| number(row, "score")).transpose()?)
        .opt("counted_day_id", over.then(|| number(row, "day_id")).transpose()?)
        .opt("end_time", over.then(|| number(row, "end_time")).transpose()?)
        .raw("economy", economy)
        .opt("token_id", row.get::<_, Option<i64>>("token_id")?)
        .raw(
            "free",
            row.get::<_, Option<String>>("price")?.as_deref() == Some(FREE_PRICE),
        )
        .end();
    Ok((body, [start.to_string(), contract, id.to_string()]))
}

/// A player's games, newest first (start time, then contract, then id, all descending), strictly after `before`.
fn games(
    db: &Connection,
    head: i64,
    player: &str,
    contract: Option<&str>,
    limit: u64,
    before: Option<[u64; 2]>,
) -> Result<String> {
    let sql = format!(
        "SELECT {GAME_COLUMNS} FROM {GAME_FROM}
         WHERE g.player_id = :p AND g.spawned_block <= :h
           AND (:contract IS NULL OR g.contract = :contract)
           AND (:cursor = 0 OR (g.start_time, g.contract, g.game_id) < (:cs, :cc, :cg))
         ORDER BY g.start_time DESC, g.contract DESC, g.game_id DESC LIMIT :n"
    );
    let [cs, cg] = before.unwrap_or_default();
    let mut statement = db.prepare_cached(&sql)?;
    let rows = statement.query_map(
        named_params! {
            ":p": player, ":h": head, ":contract": contract, ":cursor": before.is_some(), ":cs": cs as i64,
            ":cc": if before.is_some() { "challenge" } else { "" }, ":cg": cg as i64, ":n": limit as i64 + 1,
        },
        |row| game_row(row, head),
    )?;
    let rows: Vec<_> = rows.collect::<rusqlite::Result<_>>()?;
    let page = &rows[..rows.len().min(limit as usize)];
    let next = (rows.len() as u64 > limit)
        .then(|| page.last().map(|(_, key)| string(&key.join(":"))))
        .flatten();
    Ok(Obj::new()
        .raw("games", list(page.iter().map(|(body, _)| body)))
        .opt("next", next)
        .end())
}

/// A player's cobbles and credits at `head`; zeros for a player with none.
fn player_cobbles(db: &Connection, head: i64, player: &str) -> Result<String> {
    let balance = crate::chests::balance(db, player, head)?;
    let claimed = count(
        db,
        "SELECT count(*) FROM credit_claims WHERE player_id = ? AND block <= ?",
        player,
        head,
    )?;
    let spent = count(
        db,
        "SELECT count(*) FROM credit_spends WHERE player_id = ? AND block <= ?",
        player,
        head,
    )?;
    let achievements: Vec<String> = db
        .prepare_cached("SELECT id FROM cobble_claims WHERE player_id = ? AND kind = 2 AND block <= ? ORDER BY id")?
        .query_map(params![player, head], |row| Ok(row.get::<_, i64>(0)?.to_string()))?
        .collect::<rusqlite::Result<_>>()?;
    let (skins, skins_spent): (i64, i64) = db
        .prepare_cached(
            "SELECT count(*), coalesce(sum(cobbles), 0) FROM skin_purchases WHERE player_id = ? AND block <= ?",
        )?
        .query_row(params![player, head], |row| Ok((row.get(0)?, row.get(1)?)))?;
    let xp: Option<(i64, i64)> = db
        .prepare_cached("SELECT total, level FROM xp_gains WHERE player_id = ? AND block <= ? ORDER BY block DESC, tx DESC, idx DESC LIMIT 1")?
        .query_row(params![player, head], |row| Ok((row.get(0)?, row.get(1)?)))
        .optional()?;
    Ok(Obj::new()
        .str("player_id", player)
        .raw("cobbles", balance)
        .raw("credits", claimed - spent)
        .raw("credits_claimed", claimed)
        .raw("credits_spent", spent)
        .raw("achievements_claimed", list(achievements))
        .raw("skins_bought", skins)
        .raw("skins_spent", skins_spent)
        .raw("xp", xp.map_or(0, |(total, _)| total))
        .raw("level", xp.map_or(1, |(_, level)| level))
        .end())
}

/// The skin plans a word packs, one byte each, plan p in byte p - 1.
const SKIN_PLANS: usize = 19;

/// A player's owned skins per theme and its active set at `head`.
fn player_skins(db: &Connection, head: i64, player: &str) -> Result<String> {
    let mut owned: Vec<(i64, Vec<String>)> = Vec::new();
    let mut statement = db.prepare_cached(
        "SELECT theme, plan FROM skin_purchases WHERE player_id = ? AND block <= ? ORDER BY theme, plan",
    )?;
    for row in statement.query_map(params![player, head], |row| {
        Ok((row.get::<_, i64>(0)?, row.get::<_, i64>(1)?))
    })? {
        let (theme, plan) = row?;
        match owned.last_mut() {
            Some((last, plans)) if *last == theme => plans.push(plan.to_string()),
            _ => owned.push((theme, vec![plan.to_string()])),
        }
    }
    let active: Option<String> = db
        .prepare_cached("SELECT active FROM skin_actives WHERE player_id = ? AND block <= ? ORDER BY block DESC, tx DESC, idx DESC LIMIT 1")?
        .query_row(params![player, head], |row| row.get(0))
        .optional()?;
    let digits = active.as_deref().map_or("", |a| a.trim_start_matches("0x"));
    let byte = |i: usize| -> Result<String> {
        let end = digits.len().saturating_sub(2 * i);
        let pair = &digits[end.saturating_sub(2)..end];
        Ok(if pair.is_empty() {
            0
        } else {
            u8::from_str_radix(pair, 16).map_err(|e| Failure::Internal(e.to_string()))?
        }
        .to_string())
    };
    let active = (0..SKIN_PLANS).map(byte).collect::<Result<Vec<_>>>()?;
    let owned = owned
        .into_iter()
        .map(|(theme, plans)| Obj::new().raw("theme", theme).raw("plans", list(plans)).end());
    Ok(Obj::new()
        .str("player_id", player)
        .raw("owned", list(owned))
        .raw("active", list(active))
        .end())
}

/// A player's pack purchases, newest first, strictly before the cursor `(block, tx, idx)`.
fn player_packs(db: &Connection, head: i64, player: &str, limit: u64, before: Option<[u64; 3]>) -> Result<String> {
    let [cb, ct, ci] = before.unwrap_or_default();
    let mut statement = db.prepare_cached(
        "SELECT p.block, p.tx, p.idx, p.pack_id, p.cobbles, p.price, p.balance, p.time, s.referrer, s.referral
         FROM pack_purchases p JOIN sales s ON s.block = p.block AND s.tx = p.tx AND s.idx = p.sale_idx
         WHERE p.player_id = :p AND p.block <= :h
           AND (:cursor = 0 OR (p.block, p.tx, p.idx) < (:cb, :ct, :ci))
         ORDER BY p.block DESC, p.tx DESC, p.idx DESC LIMIT :n",
    )?;
    let rows = statement.query_map(
        named_params! {":p": player, ":h": head, ":cursor": before.is_some(), ":cb": cb as i64, ":ct": ct as i64, ":ci": ci as i64, ":n": limit as i64 + 1},
        |row| {
            let position = format!("{}:{}:{}", number(row, "block")?, number(row, "tx")?, number(row, "idx")?);
            let body = Obj::new()
                .raw("pack_id", number(row, "pack_id")?)
                .raw("cobbles", number(row, "cobbles")?)
                .str("price", &text(row, "price")?)
                .raw("balance", number(row, "balance")?)
                .raw("referrer", referrer(&text(row, "referrer")?))
                .str("referral", &text(row, "referral")?)
                .raw("block", number(row, "block")?)
                .raw("tx", number(row, "tx")?)
                .raw("idx", number(row, "idx")?)
                .raw("purchased_at", number(row, "time")?)
                .end();
            Ok((body, position))
        },
    )?;
    let rows: Vec<_> = rows.collect::<rusqlite::Result<_>>()?;
    let (page, next) = paged(&rows, limit);
    Ok(Obj::new()
        .str("player_id", player)
        .raw("purchases", page)
        .opt("next", next)
        .end())
}

/// The first `limit` rows as a list, and the cursor of the last when more remain.
fn paged(rows: &[(String, String)], limit: u64) -> (String, Option<String>) {
    let page = &rows[..rows.len().min(limit as usize)];
    let next = (rows.len() as u64 > limit)
        .then(|| page.last().map(|(_, at)| string(at)))
        .flatten();
    (list(page.iter().map(|(body, _)| body)), next)
}

/// An attack that ended, as the API writes it.
fn attack(row: &Row) -> rusqlite::Result<String> {
    Ok(Obj::new()
        .str("attacker", &text(row, "attacker")?)
        .raw("id", number(row, "id")?)
        .str("defender", &text(row, "defender")?)
        .raw("npc", number(row, "npc")? == 1)
        .raw("target", number(row, "target")?)
        .raw("tiles", number(row, "tiles")?)
        .raw("score", number(row, "score")?)
        .raw("stars", number(row, "stars")?)
        .raw("surrendered", number(row, "status")? == 3)
        .raw("gained", number(row, "gained")?)
        .raw("lost", number(row, "lost")?)
        .raw("opened_at", number(row, "opened_time")?)
        .raw("finished_at", number(row, "finished_time")?)
        .end())
}

/// A player's attacks that ended at `head`, made or suffered, newest first.
fn player_attacks(db: &Connection, head: i64, player: &str, side: &str, limit: u64) -> Result<String> {
    let sql = format!(
        "SELECT * FROM pvp_attacks WHERE {side} = ? AND status IN (2, 3) AND finished_block <= ?
         ORDER BY finished_block DESC, opened_block DESC, attacker DESC, id DESC LIMIT ?"
    );
    let attacks: Vec<String> = db
        .prepare_cached(&sql)?
        .query_map(params![player, head, limit as i64], attack)?
        .collect::<rusqlite::Result<_>>()?;
    Ok(Obj::new()
        .str("player_id", player)
        .str("side", side)
        .raw("attacks", list(attacks))
        .end())
}

/// Attack `id` of the player once ended at `head`; 404 when there is none.
fn player_attack(db: &Connection, head: i64, player: &str, id: u64) -> Result<String> {
    let found = db
        .prepare_cached(
            "SELECT * FROM pvp_attacks WHERE attacker = ? AND id = ? AND status IN (2, 3) AND finished_block <= ?",
        )?
        .query_row(params![player, id as i64, head], attack)
        .optional()?;
    let found = found.ok_or(Failure::NotFound("attack not found"))?;
    Ok(Obj::new().raw("attack", found).end())
}

/// What the player earned as a referrer at `head`: games and packs apart.
fn player_referrals(db: &Connection, head: i64, player: &str) -> Result<String> {
    let sum = |sql: &str| -> Result<(usize, String)> {
        let amounts: Vec<String> = db
            .prepare_cached(sql)?
            .query_map(params![player, head], |row| text(row, "referral"))?
            .collect::<rusqlite::Result<_>>()?;
        Ok((amounts.len(), decimal_sum(amounts.iter().map(String::as_str))?))
    };
    let games = sum("SELECT referral FROM purchases WHERE referrer = ? AND purchased_block <= ? AND referral <> '0'")?;
    let packs = sum("SELECT referral FROM sales WHERE referrer = ? AND block <= ? AND referral <> '0'")?;
    let part = |(count, total): &(usize, String)| Obj::new().raw("count", count).str("total", total).end();
    Ok(Obj::new()
        .str("player_id", player)
        .str("total", &decimal_sum([games.1.as_str(), packs.1.as_str()])?)
        .raw("games", part(&games))
        .raw("packs", part(&packs))
        .end())
}

/// The player's claims of the Vault's USDC, newest first, and the totals of every one, claims and collects apart.
fn player_vault_claims(
    db: &Connection,
    head: i64,
    player: &str,
    limit: u64,
    before: Option<[u64; 3]>,
) -> Result<String> {
    let (mut claims, mut collects) = (Vec::new(), Vec::new());
    let mut statement = db.prepare_cached("SELECT kind, amount FROM vault_claims WHERE account = ? AND block <= ?")?;
    for row in statement.query_map(params![player, head], |row| {
        Ok((text(row, "kind")?, text(row, "amount")?))
    })? {
        let (kind, amount) = row?;
        if kind == "collect" {
            collects.push(amount)
        } else {
            claims.push(amount)
        }
    }
    let [cb, ct, ci] = before.unwrap_or_default();
    let mut statement = db.prepare_cached(
        "SELECT block, tx, idx, tx_hash, kind, recipient, amount, time FROM vault_claims
         WHERE account = :a AND block <= :h
           AND (:cursor = 0 OR (block, tx, idx) < (:cb, :ct, :ci))
         ORDER BY block DESC, tx DESC, idx DESC LIMIT :n",
    )?;
    let rows = statement.query_map(
        named_params! {":a": player, ":h": head, ":cursor": before.is_some(), ":cb": cb as i64, ":ct": ct as i64, ":ci": ci as i64, ":n": limit as i64 + 1},
        |row| {
            let position = format!("{}:{}:{}", number(row, "block")?, number(row, "tx")?, number(row, "idx")?);
            let body = Obj::new()
                .str("kind", if text(row, "kind")? == "collect" { "collect" } else { "claim" })
                .str("amount", &text(row, "amount")?)
                .opt_str("recipient", row.get::<_, Option<String>>("recipient")?.as_deref())
                .raw("block", number(row, "block")?)
                .raw("tx", number(row, "tx")?)
                .raw("idx", number(row, "idx")?)
                .str("transaction_hash", &text(row, "tx_hash")?)
                .raw("claimed_at", number(row, "time")?)
                .end();
            Ok((body, position))
        },
    )?;
    let rows: Vec<_> = rows.collect::<rusqlite::Result<_>>()?;
    let (page, next) = paged(&rows, limit);
    Ok(Obj::new()
        .str("player_id", player)
        .str("claimed", &decimal_sum(claims.iter().map(String::as_str))?)
        .raw("count", claims.len())
        .str("collected", &decimal_sum(collects.iter().map(String::as_str))?)
        .raw("collected_count", collects.len())
        .raw("claims", page)
        .opt("next", next)
        .end())
}

/// The first Monday 00:00 UTC (1970-01-05): week 0 of the weekly quests; and a week's seconds.
const WEEK_ORIGIN: i64 = 345_600;
const WEEK_SECONDS: i64 = 604_800;

/// The player's claims for a UTC day (its quests and credits, and those of its week) and every achievement claim.
fn player_claims(db: &Connection, head: i64, player: &str, day: i64) -> Result<String> {
    let seconds = day * DAY as i64 - WEEK_ORIGIN;
    let week = (seconds >= 0).then(|| seconds.div_euclid(WEEK_SECONDS));
    let args = named_params! {":p": player, ":h": head, ":d": day, ":w": week.unwrap_or(-1)};
    let claims: Vec<String> = db
        .prepare_cached(
            "SELECT kind, id, period, cobbles, time FROM cobble_claims
             WHERE player_id = :p AND block <= :h AND (kind = 2 OR (kind = 1 AND (period = :d OR period = :w)))
             ORDER BY block, tx, idx",
        )?
        .query_map(args, |row| {
            Ok(Obj::new()
                .str(
                    "kind",
                    if number(row, "kind")? == 1 {
                        "quest"
                    } else {
                        "achievement"
                    },
                )
                .raw("id", number(row, "id")?)
                .raw("period", number(row, "period")?)
                .raw("cobbles", number(row, "cobbles")?)
                .raw("claimed_at", number(row, "time")?)
                .end())
        })?
        .collect::<rusqlite::Result<_>>()?;
    let credits: Vec<String> = db
        .prepare_cached(
            "SELECT kind, period, time FROM credit_claims
             WHERE player_id = :p AND block <= :h AND ((kind = 1 AND period = :d) OR (kind = 2 AND period = :w))
             ORDER BY block, tx, idx",
        )?
        .query_map(args, |row| {
            Ok(Obj::new()
                .str("kind", if number(row, "kind")? == 1 { "daily" } else { "weekly" })
                .raw("period", number(row, "period")?)
                .raw("claimed_at", number(row, "time")?)
                .end())
        })?
        .collect::<rusqlite::Result<_>>()?;
    Ok(Obj::new()
        .str("player_id", player)
        .raw("day", day)
        .opt("week", week)
        .raw("claims", list(claims))
        .raw("credits", list(credits))
        .end())
}

/// A definition row of `quests` or `achievements` defined at `head` with consistent tasks (the others are served nowhere).
struct Definition {
    id: i64,
    start: i64,
    end: i64,
    duration: i64,
    period: i64,
    tasks: Vec<(i64, i64)>,
    points: i64,
    /// The retirement at or below `head`: its position and its time.
    retired: Option<([i64; 3], i64)>,
}

fn definitions(db: &Connection, head: i64, table: &str) -> Result<Vec<Definition>> {
    let (id, schedule, points) = match table {
        "quests" => ("quest_id", "duration, period", "0"),
        _ => ("achievement_id", "0, 0", "points"),
    };
    let sql = format!(
        "SELECT {id}, start_time, end_time, {schedule}, tasks, {points}, retired_block, retired_tx, retired_idx, retired_time
         FROM {table} WHERE def_block <= ? ORDER BY {id}"
    );
    let mut statement = db.prepare_cached(&sql)?;
    let rows = statement.query_map([head], |row| {
        let retired = match row.get::<_, Option<i64>>(7)? {
            Some(block) if block <= head => Some((
                [block, number(row, "retired_tx")?, number(row, "retired_idx")?],
                number(row, "retired_time")?,
            )),
            _ => None,
        };
        Ok((
            row.get(0)?,
            row.get(1)?,
            row.get(2)?,
            row.get(3)?,
            row.get(4)?,
            row.get::<_, String>(5)?,
            row.get(6)?,
            retired,
        ))
    })?;
    let mut out = Vec::new();
    for row in rows {
        let (id, start, end, duration, period, tasks, points, retired) = row?;
        let tasks = quests::tasks_of(&tasks)?;
        let mut ids = std::collections::HashSet::new();
        if !tasks.is_empty() && tasks.iter().all(|(task, total)| *total > 0 && ids.insert(*task)) {
            out.push(Definition {
                id,
                start,
                end,
                duration,
                period,
                tasks,
                points,
                retired,
            });
        }
    }
    Ok(out)
}

fn tasks_json(progress: &quests::Progress) -> String {
    list(progress.tasks.iter().map(|(task, total, count)| {
        Obj::new()
            .raw("task_id", task)
            .raw("total", total)
            .raw("count", count)
            .end()
    }))
}

/// A player's quests of a UTC day: each quest active at some second of the day, with the progress of that interval.
fn player_quests(db: &Connection, head: i64, player: &str, day: i64) -> Result<String> {
    let day_start = day * DAY as i64;
    let mut out = Vec::new();
    let mut reports = db.prepare_cached(
        "SELECT task_id, count, time FROM progress
         WHERE kind = 'quest' AND player_id = :p AND block <= :h AND time >= :from AND time < :to
           AND (:rb IS NULL OR (block, tx, idx) < (:rb, :rt, :ri))
         ORDER BY block, tx, idx",
    )?;
    for quest in definitions(db, head, "quests")? {
        if quest.retired.is_some_and(|(_, time)| time <= day_start) {
            continue;
        }
        let schedule = Schedule {
            start: quest.start.into(),
            end: quest.end.into(),
            duration: quest.duration.into(),
            period: quest.period.into(),
        };
        let Some(reference) = quests::first_active(schedule, day_start.into(), (day_start + DAY as i64).into()) else {
            continue;
        };
        let interval = quests::interval_id(schedule, reference).unwrap_or(0);
        let (from, to) = quests::interval_span(schedule, interval);
        let wide = |n: i128| i64::try_from(n).unwrap_or(if n < 0 { i64::MIN } else { i64::MAX });
        let [rb, rt, ri] = quest.retired.map(|(at, _)| at.map(Some)).unwrap_or_default();
        let rows = reports.query_map(
            named_params! {":p": player, ":h": head, ":from": wide(from), ":to": wide(to), ":rb": rb, ":rt": rt, ":ri": ri},
            |row| Ok(Report { task: row.get(0)?, count: row.get(1)?, time: row.get(2)? }),
        )?;
        let progress = quests::replay(&quest.tasks, rows.collect::<rusqlite::Result<Vec<_>>>()?);
        out.push(
            Obj::new()
                .raw("quest_id", quest.id)
                .raw("interval_id", interval)
                .raw("tasks", tasks_json(&progress))
                .raw("completed", progress.completed)
                .opt("completed_at", progress.completed_at)
                .raw("retired", quest.retired.is_some())
                .end(),
        );
    }
    Ok(Obj::new()
        .str("player_id", player)
        .raw("day", day)
        .raw("start_time", day_start)
        .raw("end_time", day_start + DAY as i64)
        .raw("quests", list(out))
        .end())
}

/// A player's achievements: the reports in each one's window and before its retirement (the chain's, and the podium
/// credits of the days closed at `head`).
fn player_achievements(db: &Connection, head: i64, player: &str) -> Result<String> {
    let rows: Vec<([i64; 3], Report)> = db
        .prepare_cached(&format!(
            "SELECT block, tx, idx, task_id, count, time FROM (
               SELECT block, tx, idx, task_id, count, time FROM progress
               WHERE kind = 'achievement' AND player_id = :p AND block <= :h AND task_id <> {PODIUM_TASK}
               UNION ALL
               SELECT close_block AS block, -1 AS tx, day_id AS idx, {PODIUM_TASK} AS task_id, 1 AS count, day_end AS time
               FROM podium WHERE player_id = :p AND close_block <= :h
             ) ORDER BY block, tx, idx"
        ))?
        .query_map(named_params! {":p": player, ":h": head}, |row| {
            Ok(([row.get(0)?, row.get(1)?, row.get(2)?], Report { task: row.get(3)?, count: row.get(4)?, time: row.get(5)? }))
        })?
        .collect::<rusqlite::Result<_>>()?;
    let mut points = 0;
    let mut out = Vec::new();
    for achievement in definitions(db, head, "achievements")? {
        let counted = rows.iter().filter(|(position, report)| {
            quests::in_window(achievement.start, achievement.end, report.time)
                && achievement.retired.is_none_or(|(retired, _)| *position < retired)
        });
        let progress = quests::replay(&achievement.tasks, counted.map(|(_, report)| *report));
        if progress.completed {
            points += achievement.points;
        }
        out.push(
            Obj::new()
                .raw("achievement_id", achievement.id)
                .raw("points", achievement.points)
                .raw("tasks", tasks_json(&progress))
                .raw("completed", progress.completed)
                .opt("completed_at", progress.completed_at)
                .raw("retired", achievement.retired.is_some())
                .end(),
        );
    }
    Ok(Obj::new()
        .str("player_id", player)
        .raw("points", points)
        .raw("achievements", list(out))
        .end())
}

/// The leaderboard of a tournament: one row per player, the best game, ranked; `:p` one player's row.
pub const BOARD: &str = "
  WITH counted AS (
    SELECT player_id, game_id, score, end_time, over_block, over_tx, over_idx,
      ROW_NUMBER() OVER (PARTITION BY player_id ORDER BY score DESC, over_block, over_tx, over_idx) AS pr
    FROM games
    WHERE over = 1 AND day_id = :t AND over_block <= :h
  ),
  best AS (SELECT * FROM counted WHERE pr = 1),
  ranked AS (
    SELECT *, ROW_NUMBER() OVER (ORDER BY score DESC, over_block, over_tx, over_idx) AS rank FROM best
  )
  SELECT ranked.rank AS rank, ranked.player_id AS player_id,
    ranked.score AS best_score, ranked.game_id AS best_game_id, ranked.end_time AS finished_at,
    (SELECT price = '0x0000000000000000000000000000000000000000000000000000000000000000' FROM games b
       WHERE b.contract = 'challenge' AND b.game_id = ranked.game_id) AS best_free,
    (SELECT count(*) FROM counted c WHERE c.player_id = ranked.player_id) AS games_finished,
    (SELECT count(*) FROM games g WHERE g.contract = 'challenge' AND g.spawn_day = :t
       AND g.player_id = ranked.player_id AND g.spawned_block <= :h) AS games_played
  FROM ranked
  WHERE (:p IS NULL OR ranked.player_id = :p)
  ORDER BY ranked.rank
  LIMIT :limit OFFSET :offset";

/// A leaderboard row, its name (on chain) last.
pub fn board_entry(db: &Connection, head: i64, row: &Row, names: Option<&Resolver>) -> Result<String> {
    let player = text(row, "player_id")?;
    Ok(Obj::new()
        .raw("rank", number(row, "rank")?)
        .str("player_id", &player)
        .raw("best_score", number(row, "best_score")?)
        .raw("best_game_id", number(row, "best_game_id")?)
        .raw("games_played", number(row, "games_played")?)
        .raw("games_finished", number(row, "games_finished")?)
        .raw("finished_at", number(row, "finished_at")?)
        .raw("free", number(row, "best_free")? == 1)
        .raw("name", display_name(db, head, &player, names)?)
        .end())
}

/// The player's row of a tournament's leaderboard, or null (always for tournament 0, no tournament).
fn tournament_entry(db: &Connection, head: i64, player: &str, id: u64, names: Option<&Resolver>) -> Result<String> {
    let mut entry = None;
    if id != 0 {
        let mut statement = db.prepare_cached(BOARD)?;
        let mut rows =
            statement.query(named_params! {":t": id as i64, ":h": head, ":p": player, ":limit": 1, ":offset": 0})?;
        if let Some(row) = rows.next()? {
            entry = Some(board_entry(db, head, row, names)?);
        }
    }
    Ok(Obj::new().raw("tournament_id", id).opt("entry", entry).end())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_player_id_is_a_padded_felt() {
        let id = format!("0x{}", "A".repeat(64));
        assert!(player_id(&id).is_err());
        assert_eq!(
            player_id(&format!("0x{:0>64}", "A1")).unwrap(),
            format!("0x{:0>64}", "a1")
        );
        assert!(player_id("0xa1").is_err());
        assert_eq!(MAX_TOURNAMENT_ID, 104_249_991_373);
    }

    #[test]
    fn the_cursors_are_strict() {
        assert_eq!(position(Some("8:2:1")).unwrap(), Some([8, 2, 1]));
        assert!(position(Some("08:2:1")).is_err());
        assert!(position(Some("8:2")).is_err());
        assert!(position(Some("8::1")).is_err());
        assert_eq!(games_cursor(Some("1040000:challenge:4")).unwrap(), Some([1_040_000, 4]));
        assert!(games_cursor(Some("1:challenge:0")).is_err());
        assert!(games_cursor(Some("1:challenge:4294967296")).is_err());
        assert!(games_cursor(Some("1:tutorial:4")).is_err());
    }
}
