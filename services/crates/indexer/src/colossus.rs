//! The Colossus (#1229, part 6; `colossus.md`, "On chain"): `Colossus`'s weekly sites, their boards raised, the tiles laid,
//! the tiers reached, the completions and the claims, read by this indexer only into `colossus.sql`. Every event is checked
//! against the contract's rules (`colossus/rules.cairo`, `components/colossus.cairo`): a site's rings from the builders of
//! the last site opened, a board raised once and before any tile, a tile's card (of the builder's hand: its plan is
//! `rules::hand_plan` of the week's seed, never used before), its board (raised, the heart once the gauge reaches 50 %),
//! its hole (neither laid nor sealed), the holes it seals, the gauge after it, the tiers and the completion it reaches, a
//! claim's tiers (those reached and not claimed) and place (in the top ten, once, the week over) and its Cobbles. A
//! disagreement is a halt. The start's tiles, the stones a closing sets and the fair-play rules are the contract's grid's:
//! not recomputed. Routes: a week's site (its gauge, tiers, boards, top ten, the viewer's week), its builders by stones,
//! a board's tiles and seals.

use paved_chain::events::Indexed;
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use starknet_types_core::felt::Felt;
use starknet_types_core::hash::{Poseidon, StarkHash};

use crate::api::{BadRequest, Failure, Read, integer, limit_of, parameters};
use crate::fields::Fields;
use crate::json::{Obj, list};
use crate::names::Resolver;
use crate::players::{U32_MAX, display_name, player_id};
use crate::store::{Error, Result};

/// The cards a day brings each builder, the days of a week (`rules::RATION`, `DAYS`): 21 cards.
const RATION: i64 = 3;
const CARDS: i64 = 21;
/// The plan codes of the shipped plans, and the most rings (`rules::MAX_RINGS`).
const PLANS: i64 = 19;
const MAX_RINGS: i64 = 20;
/// The tiers of the gauge (`rules::tier`): their share in percent and the Cobbles each pays.
const TIERS: [(i64, i64); 4] = [(25, 10), (50, 15), (75, 20), (100, 30)];
/// The gauge that opens the heart, in percent (`rules::HEART_SHARE`).
const HEART_SHARE: i64 = 50;
/// The base deck's copies of each plan code (`elements/decks/base.cairo`): 72 cards in plan code order.
const DECK: [u64; 19] = [1, 4, 3, 3, 3, 2, 5, 5, 4, 8, 5, 3, 9, 3, 3, 4, 1, 4, 2];

type Answer = std::result::Result<String, Failure>;

/// The lots a side of a site of `rings` rings (`rules::lots`).
fn lots(rings: i64) -> i64 {
    2 * rings + 2
}

/// The districts of a site (`rules::districts`): every lot but the heart's four. Board 0 is the heart, 1 to this the
/// districts.
pub fn districts(rings: i64) -> i64 {
    lots(rings) * lots(rings) - 4
}

/// The cells of a site (`rules::cells`): 64 a lot.
pub fn cells(rings: i64) -> i64 {
    lots(rings) * lots(rings) * 64
}

/// `rules::rings_for`: the fewest rings holding 10 holes a builder of the last site, 20 at most.
pub fn rings_for(builders: i64) -> i64 {
    (1..MAX_RINGS)
        .find(|&r| lots(r) * lots(r) * 36 / 10 >= builders)
        .unwrap_or(MAX_RINGS)
}

/// `rules::stones_for`: the stones a share (percent) of `cells` asks, rounded up.
pub fn stones_for(cells: i64, share: i64) -> i64 {
    (cells * share + 99) / 100
}

/// `rules::top_cobbles`: the Cobbles of a place among the builders (1 first): 150, 100, 75, then 50 to the 10th.
pub fn top_cobbles(place: i64) -> i64 {
    match place {
        1 => 150,
        2 => 100,
        3 => 75,
        4..=10 => 50,
        _ => 0,
    }
}

/// The Cobbles of the tiers of `bits` (bit `t` for tier `t`).
fn tier_cobbles(bits: i64) -> i64 {
    (0..4).filter(|t| bits & (1 << t) != 0).map(|t| TIERS[t].1).sum()
}

/// A board's side: the heart's 16, a district's 8; and its holes at the start (36 of 64 cells).
pub fn size_of(board: i64) -> i64 {
    if board == 0 { 16 } else { 8 }
}

fn holes_of(board: i64) -> i64 {
    size_of(board) * size_of(board) * 36 / 64
}

/// `rules::hand_plan`: the plan code of card `card` (`3 d + s`) of `player`'s hand in the week of seed `seed`, the base
/// deck's card of index `(word >> 32 s) mod 2^32 mod 72`, the word `Poseidon(seed, d, player)`.
pub fn hand_plan(seed: &str, player: &str, card: i64) -> i64 {
    let felt = |hex: &str| Felt::from_hex(hex).unwrap_or_default();
    let (day, slot) = (card / RATION, card % RATION);
    let word = Poseidon::hash_array(&[felt(seed), Felt::from(day.max(0) as u64), felt(player)]);
    let low = word.to_bytes_be()[16..]
        .iter()
        .fold(0u128, |low, byte| (low << 8) | u128::from(*byte));
    let mut index = ((low >> (32 * slot.clamp(0, 2))) & 0xffff_ffff) as u64 % 72;
    for (code, copies) in DECK.iter().enumerate() {
        if index < *copies {
            return code as i64 + 1;
        }
        index -= copies;
    }
    0
}

/// The decoder's rules: a site's rings, a board of the largest site, a start's stones within its cells, a tile's card of
/// the week, its plan, orientation and cell, its seals on the board, a tier, a claim's tiers and place and its Cobbles.
pub fn decode(event: Indexed, datum: impl Fn(usize) -> u64) -> std::result::Result<(), String> {
    let int = |at: usize| i64::try_from(datum(at)).unwrap_or(i64::MAX);
    let board_ok = |board: i64| board <= districts(MAX_RINGS);
    match event {
        Indexed::ColossusOpened if !(1..=MAX_RINGS).contains(&int(0)) => Err(format!("rings {}", int(0))),
        Indexed::BoardRaised if !board_ok(int(0)) || int(1) > size_of(int(0)) * size_of(int(0)) => {
            Err(format!("board {}, {} stones", int(0), int(1)))
        }
        Indexed::TilePlaced => {
            let [board, card, plan, orientation, x, y, _, count] = std::array::from_fn(&int);
            let size = size_of(board);
            if !board_ok(board) || card >= CARDS || !(1..=PLANS).contains(&plan) || !(1..=4).contains(&orientation) {
                return Err(format!(
                    "board {board}, card {card}, plan {plan}, orientation {orientation}"
                ));
            }
            if x >= size || y >= size || count >= holes_of(board) {
                return Err(format!("cell ({x}, {y}) of a side {size}, {count} holes sealed"));
            }
            match (0..count as usize)
                .map(|n| int(8 + n))
                .find(|&cell| cell >= size * size)
            {
                Some(cell) => Err(format!("a sealed cell {cell} past the board's {}", size * size)),
                None => Ok(()),
            }
        }
        Indexed::TierReached if int(0) >= 4 => Err(format!("tier {}", int(0))),
        Indexed::ColossusClaimed => {
            let [tiers, place, cobbles] = std::array::from_fn(&int);
            let expected = tier_cobbles(tiers) + top_cobbles(place);
            if tiers >= 16 || place > 10 || cobbles == 0 || cobbles != expected {
                return Err(format!(
                    "tiers {tiers:#b}, place {place}, {cobbles} cobbles; the rules give {expected}"
                ));
            }
            Ok(())
        }
        _ => Ok(()),
    }
}

/// A builder of a week: their tiles, stones, the time they reached them (their first tile's with no stone), the cards
/// used (bit `3 d + s`).
struct Builder {
    player: String,
    tiles: i64,
    stones: i64,
    at: i64,
    used: i64,
}

/// The builders of `week` at `head` in the top ten's order (`packing::before`): more stones, then the earlier total,
/// then the lower address (the padded hex texts compare as the numbers). A compacted week's from its builders' rows.
fn builders(db: &Connection, head: i64, week: i64) -> rusqlite::Result<Vec<Builder>> {
    let sql = "SELECT player, tiles, stones, at, used FROM (
                 SELECT player, count(*) AS tiles, sum(stones) AS stones,
                 coalesce(max(CASE WHEN stones > 0 THEN time END), min(time)) AS at, sum(1 << card) AS used
                 FROM colossus_tiles WHERE week = ?1 AND block <= ?2 GROUP BY player
                 UNION ALL
                 SELECT player, tiles, stones, at, used FROM colossus_builders WHERE week = ?1 AND block <= ?2
               ) ORDER BY stones DESC, at, player";
    let mut statement = db.prepare_cached(sql)?;
    let rows = statement.query_map([week, head], |r| {
        Ok(Builder {
            player: r.get(0)?,
            tiles: r.get(1)?,
            stones: r.get(2)?,
            at: r.get(3)?,
            used: r.get(4)?,
        })
    })?;
    rows.collect()
}

/// The tiers of `week` reached at `head`, bit `t` for tier `t`.
fn reached_bits(db: &Connection, head: i64, week: i64) -> rusqlite::Result<i64> {
    let sql = "SELECT coalesce(sum(1 << tier), 0) FROM colossus_tiers WHERE week = ?1 AND block <= ?2";
    db.prepare_cached(sql)?.query_row([week, head], |r| r.get(0))
}

/// The site's stones before the next tile: the last tile's gauge, or the starts' stones before the first.
fn gauge(tx: &Transaction<'_>, week: i64) -> rusqlite::Result<i64> {
    let sql = "SELECT gauge FROM colossus_tiles WHERE week = ?1 ORDER BY block DESC, tx DESC, idx DESC LIMIT 1";
    match tx.query_row(sql, [week], |r| r.get(0)).optional()? {
        Some(gauge) => Ok(gauge),
        None => tx.query_row(
            "SELECT coalesce(sum(raised), 0) FROM colossus_boards WHERE week = ?1",
            [week],
            |r| r.get(0),
        ),
    }
}

/// The tiers and the completion recorded for `week` against the gauge after an event of tx `[block, tx]`: every tier
/// whose share the gauge reaches and no other (`reach`, whose events come before the tile's in its transaction), the site
/// complete when the gauge fills its cells, by the tile's builder (`capstone`; None for a raise, which never completes).
fn reached(
    tx: &Transaction<'_>,
    week: i64,
    rings: i64,
    gauge: i64,
    [at, t]: [i64; 2],
    capstone: Option<&str>,
) -> Result<Option<String>> {
    let bits = reached_bits(tx, i64::MAX, week)?;
    let expected = (0..4)
        .filter(|&n| gauge >= stones_for(cells(rings), TIERS[n].0))
        .map(|n| 1 << n)
        .sum::<i64>();
    let sql = "SELECT block, tx, capstone FROM colossus_completions WHERE week = ?1";
    let completion: Option<(i64, i64, String)> = tx
        .query_row(sql, [week], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
        .optional()?;
    let complete = gauge >= cells(rings);
    let by = completion
        .as_ref()
        .map(|(b, x, who)| ((*b, *x) == (at, t), who.as_str()));
    let fits = match by {
        None => !complete,
        Some((this, who)) => complete && this && capstone == Some(who),
    };
    Ok((bits != expected || !fits).then(|| {
        format!(
            "gauge {gauge} of {}: tiers {bits:#b} recorded, it reaches {expected:#b}; completion {completion:?}",
            cells(rings)
        )
    }))
}

/// Applies a Colossus event (`apply::event`) at `[block, tx, idx, time]`: each one checked against the contract's rules.
pub(crate) fn apply(tx: &Transaction<'_>, f: &Fields, event: Indexed, [at, t, i, time]: [i64; 4]) -> Result<()> {
    let week = f.int("period");
    let player = f.padded("player_id");
    let halt = |why: String| {
        Err(Error::Halt(format!(
            "{} in block {at}: week {week}, {why}",
            event.name()
        )))
    };
    let sql = "SELECT rings, seed FROM colossus_sites WHERE week = ?1";
    let site: Option<(i64, String)> = tx.query_row(sql, [week], |r| Ok((r.get(0)?, r.get(1)?))).optional()?;
    let Some((rings, seed)) = site else {
        if event != Indexed::ColossusOpened {
            return halt("no site opened".into());
        }
        let sql = "SELECT week FROM colossus_sites ORDER BY block DESC, tx DESC, idx DESC LIMIT 1";
        let last: Option<i64> = tx.query_row(sql, [], |r| r.get(0)).optional()?;
        let count = match last {
            Some(last) => builders(tx, i64::MAX, last)?.len() as i64,
            None => 0,
        };
        let rings = f.int("rings");
        if rings != rings_for(count) {
            return halt(format!(
                "rings {rings}; the {count} builders of the last site opened ({last:?}) give {}",
                rings_for(count)
            ));
        }
        let sql = "INSERT INTO colossus_sites (block, tx, idx, week, rings, seed) VALUES (?1, ?2, ?3, ?4, ?5, ?6)";
        tx.execute(sql, params![at, t, i, week, rings, f.padded("seed")])?;
        return Ok(());
    };
    match event {
        Indexed::ColossusOpened => return halt("opened already".into()),
        Indexed::BoardRaised => {
            let (board, stones) = (f.int("board"), f.int("stones"));
            let sql = "SELECT 1 FROM colossus_tiles WHERE week = ?1 LIMIT 1";
            let tiled = tx.query_row(sql, [week], |_| Ok(())).optional()?.is_some();
            let sql = "INSERT INTO colossus_boards (block, week, board, raised) VALUES (?1, ?2, ?3, ?4)";
            if board > districts(rings) || tiled || tx.execute(sql, params![at, week, board, stones]).is_err() {
                return halt(format!(
                    "board {board} of {}: raised already, or after a tile",
                    districts(rings)
                ));
            }
            if let Some(why) = reached(tx, week, rings, gauge(tx, week)?, [at, t], None)? {
                return halt(why);
            }
        }
        Indexed::TierReached => {
            let (tier, when) = (f.int("tier"), f.int("at"));
            let sql = "INSERT INTO colossus_tiers (block, week, tier, at) VALUES (?1, ?2, ?3, ?4)";
            if when != time || tx.execute(sql, params![at, week, tier, when]).is_err() {
                return halt(format!(
                    "tier {tier} at {when}, the block's time {time}: or reached already"
                ));
            }
        }
        Indexed::ColossusCompleted => {
            let sql = "INSERT INTO colossus_completions (block, tx, week, capstone, time) VALUES (?1, ?2, ?3, ?4, ?5)";
            if tx
                .execute(sql, params![at, t, week, f.padded("capstone"), time])
                .is_err()
            {
                return halt("completed already".into());
            }
        }
        Indexed::TilePlaced => {
            let [board, card, plan, orientation, x, y, stones, after] =
                ["board", "card", "plan", "orientation", "x", "y", "stones", "gauge"].map(|n| f.int(n));
            let sealed: Vec<i64> = f
                .list("sealed")
                .as_array()
                .map(|cells| cells.iter().filter_map(|c| c.as_i64()).collect())
                .unwrap_or_default();
            let raised: i64 = tx.query_row("SELECT count(*) FROM colossus_boards WHERE week = ?1", [week], |r| {
                r.get(0)
            })?;
            let before = gauge(tx, week)?;
            let sql = "SELECT 1 FROM colossus_claims WHERE week = ?1 AND place != 0";
            let over = tx.query_row(sql, [week], |_| Ok(())).optional()?.is_some();
            let heart = board != 0 || before >= stones_for(cells(rings), HEART_SHARE);
            if raised != districts(rings) + 1 || before >= cells(rings) || board > districts(rings) || !heart || over {
                return halt(format!(
                    "board {board} of {player}: {raised} boards raised, gauge {before} of {}, or the week over",
                    cells(rings)
                ));
            }
            let sql = "SELECT card FROM colossus_tiles WHERE week = ?1 AND player = ?2";
            let mut statement = tx.prepare_cached(sql)?;
            let used = statement
                .query_map(params![week, player], |r| r.get::<_, i64>(0))?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            let dealt = hand_plan(&seed, &player, card);
            if used.contains(&card) || plan != dealt {
                return halt(format!(
                    "card {card} of {player} (plan {plan}, the hand's {dealt}): used already, or not theirs"
                ));
            }
            let size = size_of(board);
            let taken = |cell: i64| -> rusqlite::Result<bool> {
                let sql = "SELECT 1 FROM colossus_tiles WHERE week = ?1 AND board = ?2 AND x = ?3 AND y = ?4
                           UNION ALL SELECT 1 FROM colossus_seals WHERE week = ?1 AND board = ?2 AND cell = ?5";
                let found = tx
                    .prepare_cached(sql)?
                    .query_row(params![week, board, cell % size, cell / size, cell], |_| Ok(()))
                    .optional()?;
                Ok(found.is_some())
            };
            let cell = y * size + x;
            let mut cells_given = sealed.clone();
            cells_given.push(cell);
            cells_given.sort_unstable();
            let mut bad = cells_given.windows(2).any(|w| w[0] == w[1]);
            for &c in &cells_given {
                bad = bad || taken(c)?;
            }
            let sql = "SELECT count(*), coalesce(sum(stones + sealed), 0), coalesce(sum(sealed), 0) FROM colossus_tiles
                       WHERE week = ?1 AND board = ?2";
            let (laid, added, seals): (i64, i64, i64) =
                tx.query_row(sql, params![week, board], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
            let sql = "SELECT raised FROM colossus_boards WHERE week = ?1 AND board = ?2";
            let start: i64 = tx.query_row(sql, params![week, board], |r| r.get(0))?;
            let count = sealed.len() as i64;
            let left = holes_of(board) - laid - seals;
            let full = start + added + stones + count > size * size;
            if bad || 1 + count > left || full || after != before + stones + count {
                return halt(format!(
                    "({x}, {y}) of board {board} by {player}, {stones} stones, sealed {sealed:?}, gauge {after}: a cell \
                     taken, {left} holes left, or the gauge {before} before"
                ));
            }
            let sql = "INSERT INTO colossus_tiles (block, tx, idx, time, week, player, board, card, plan, orientation, x,
                       y, stones, sealed, gauge) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)";
            let row = params![
                at,
                t,
                i,
                time,
                week,
                player,
                board,
                card,
                plan,
                orientation,
                x,
                y,
                stones,
                count,
                after
            ];
            tx.execute(sql, row)?;
            let sql = "INSERT INTO colossus_seals (block, week, board, cell) VALUES (?1, ?2, ?3, ?4)";
            for c in &sealed {
                tx.execute(sql, params![at, week, board, c])?;
            }
            if let Some(why) = reached(tx, week, rings, after, [at, t], Some(&player))? {
                return halt(why);
            }
        }
        _ => {
            let [tiers, place, cobbles] = ["tiers", "place", "cobbles"].map(|n| f.int(n));
            let ranked = builders(tx, i64::MAX, week)?;
            let me = ranked.iter().position(|b| b.player == player);
            let reached = reached_bits(tx, i64::MAX, week)?;
            let sql = "SELECT tiers, place FROM colossus_claims WHERE week = ?1 AND player = ?2";
            let mut statement = tx.prepare_cached(sql)?;
            let before = statement
                .query_map(params![week, player], |r| {
                    Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?))
                })?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            let claimed = before.iter().fold(0, |bits, (t, _)| bits | t);
            let top_claimed = before.iter().any(|(_, p)| *p != 0);
            let place_ok = place == 0 || (!top_claimed && me.map(|m| m as i64 + 1) == Some(place));
            if me.is_none() || tiers != reached & !claimed || !place_ok {
                return halt(format!(
                    "{player}: tiers {tiers:#b} (reached {reached:#b}, claimed {claimed:#b}), place {place} (theirs \
                     {:?}, claimed {top_claimed})",
                    me.map(|m| m + 1)
                ));
            }
            let sql = "INSERT INTO colossus_claims (block, idx, week, player, tiers, place, cobbles)
                       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)";
            tx.execute(sql, params![at, i, week, player, tiers, place, cobbles])?;
        }
    }
    Ok(())
}

/// Compacts the weeks over at `floor`, those whose next site is opened at or below it (no rewind reaches them, and the
/// contract takes no tile for them): each builder's tiles become one `colossus_builders` row (their tiles, stones, time,
/// cards used) and each board's its counters; the tiles and the seals are deleted. The site, its boards, tiers,
/// completion and claims stay, and every route answers as before but a board's tiles and seals.
pub fn prune(db: &Connection, floor: i64) -> rusqlite::Result<usize> {
    let over = "EXISTS (SELECT 1 FROM colossus_sites s WHERE s.week > d.week AND s.block <= ?1)";
    db.execute(
        &format!(
            "INSERT INTO colossus_builders (block, week, player, tiles, stones, at, used)
             SELECT ?1, week, player, count(*), sum(stones), coalesce(max(CASE WHEN stones > 0 THEN time END), min(time)),
             sum(1 << card) FROM colossus_tiles AS d WHERE {over} GROUP BY week, player"
        ),
        [floor],
    )?;
    let on = "FROM colossus_tiles t WHERE t.week = d.week AND t.board = d.board";
    db.execute(
        &format!(
            "UPDATE colossus_boards AS d SET added = added + (SELECT coalesce(sum(t.stones + t.sealed), 0) {on}),
             tiles = tiles + (SELECT count(*) {on}), sealed = sealed + (SELECT coalesce(sum(t.sealed), 0) {on}),
             compacted = 1 WHERE compacted = 0 AND {over}"
        ),
        [floor],
    )?;
    let seals = db.execute(&format!("DELETE FROM colossus_seals AS d WHERE {over}"), [floor])?;
    Ok(seals + db.execute(&format!("DELETE FROM colossus_tiles AS d WHERE {over}"), [floor])?)
}

/// The read of `/v1/colossus/weeks/{week}`, `.../builders` or `.../boards/{board}`.
pub fn route(parts: &[&str], query: &str) -> std::result::Result<Option<Read>, BadRequest> {
    let at = |value: u64| i64::try_from(value).unwrap_or(i64::MAX);
    let week = |w: &str| integer(Some(w), "week", 0, U32_MAX).map(|w| w as i64);
    Ok(Some(match parts {
        ["", "v1", "colossus", "weeks", w] => {
            let p = parameters(query, &[], &["viewer"])?;
            let (week, viewer) = (week(w)?, p.get("viewer").map(|v| player_id(v)).transpose()?);
            Box::new(move |db, served, names| week_answer(db, at(served.number), week, viewer.as_deref(), names))
        }
        ["", "v1", "colossus", "weeks", w, "builders"] => {
            let p = parameters(query, &[], &["limit", "offset", "viewer"])?;
            let limit = limit_of(p.get("limit").map(String::as_str))? as usize;
            let offset = p
                .get("offset")
                .map_or(Ok(0), |o| integer(Some(o), "offset", 0, U32_MAX))? as usize;
            let (week, viewer) = (week(w)?, p.get("viewer").map(|v| player_id(v)).transpose()?);
            Box::new(move |db, served, names| {
                builders_answer(db, at(served.number), week, [limit, offset], viewer.as_deref(), names)
            })
        }
        ["", "v1", "colossus", "weeks", w, "boards", b] => {
            parameters(query, &[], &[])?;
            let (week, board) = (week(w)?, integer(Some(b), "board", 0, U32_MAX)? as i64);
            Box::new(move |db, served, _| board_answer(db, at(served.number), week, board))
        }
        _ => return Ok(None),
    }))
}

/// The site of `week` at `head`: its rings and seed; 404 before its open.
fn site(db: &Connection, head: i64, week: i64) -> std::result::Result<(i64, String), Failure> {
    let sql = "SELECT rings, seed FROM colossus_sites WHERE week = ?1 AND block <= ?2";
    let found = db
        .prepare_cached(sql)?
        .query_row([week, head], |r| Ok((r.get(0)?, r.get(1)?)))
        .optional()?;
    found.ok_or(Failure::NotFound("site not found"))
}

/// A builder of the ranking at `place` as JSON.
fn row(db: &Connection, head: i64, place: usize, b: &Builder, names: Option<&Resolver>) -> Answer {
    let obj = Obj::new()
        .raw("place", place)
        .str("player_id", &b.player)
        .raw("name", display_name(db, head, &b.player, names)?);
    let obj = obj.raw("tiles", b.tiles).raw("stones", b.stones).raw("at", b.at);
    Ok(obj.raw("cobbles", top_cobbles(place as i64)).end())
}

/// The boards raised of `week` at `head`: `[board, raised, stones, holes, tiles]` each, in board order.
fn lots_of(db: &Connection, head: i64, week: i64) -> rusqlite::Result<Vec<[i64; 5]>> {
    let sql = "SELECT b.board, b.raised, b.raised + b.added + coalesce(sum(t.stones + t.sealed), 0),
               b.tiles + count(t.board), b.sealed + coalesce(sum(t.sealed), 0)
               FROM colossus_boards b LEFT JOIN colossus_tiles t ON t.week = b.week AND t.board = b.board
               AND t.block <= ?2 WHERE b.week = ?1 AND b.block <= ?2 GROUP BY b.board ORDER BY b.board";
    let mut statement = db.prepare_cached(sql)?;
    let rows = statement.query_map([week, head], |r| {
        let [board, raised, stones, tiles, sealed]: [i64; 5] = [r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?];
        Ok([board, raised, stones, holes_of(board) - tiles - sealed, tiles])
    })?;
    rows.collect()
}

/// The week's site: its season, rings, seed, cells, boards raised, gauge, builders, the heart, the tiers, the completion,
/// each board, the top ten and the viewer's week.
fn week_answer(db: &Connection, head: i64, week: i64, viewer: Option<&str>, names: Option<&Resolver>) -> Answer {
    let (rings, seed) = site(db, head, week)?;
    let lots = lots_of(db, head, week)?;
    let stones: i64 = lots.iter().map(|l| l[2]).sum();
    let all = cells(rings);
    let sql = "SELECT tier, at FROM colossus_tiers WHERE week = ?1 AND block <= ?2";
    let mut statement = db.prepare_cached(sql)?;
    let mut reached = [None; 4];
    for found in statement.query_map([week, head], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?)))? {
        let (tier, when) = found?;
        reached[tier.clamp(0, 3) as usize] = Some(when);
    }
    let tiers = (0..4).map(|t| {
        let (share, cobbles) = TIERS[t];
        let obj = Obj::new()
            .raw("tier", t)
            .raw("share", share)
            .raw("stones", stones_for(all, share));
        obj.raw("cobbles", cobbles).opt("reached_at", reached[t]).end()
    });
    let sql = "SELECT capstone, time, block FROM colossus_completions WHERE week = ?1 AND block <= ?2";
    let completed = db
        .prepare_cached(sql)?
        .query_row([week, head], |r| {
            let obj = Obj::new().str("capstone", &r.get::<_, String>(0)?);
            Ok(obj
                .raw("at", r.get::<_, i64>(1)?)
                .raw("block", r.get::<_, i64>(2)?)
                .end())
        })
        .optional()?;
    let boards = lots.iter().map(|[board, raised, stones, holes, tiles]| {
        let obj = Obj::new().raw("board", board).raw("raised", raised);
        obj.raw("stones", stones).raw("holes", holes).raw("tiles", tiles).end()
    });
    let ranked = builders(db, head, week)?;
    let mut top = Vec::new();
    for (at, b) in ranked.iter().enumerate().take(10) {
        top.push(row(db, head, at + 1, b, names)?);
    }
    let own = match viewer {
        Some(viewer) => Some(me(db, head, week, viewer, &ranked)?),
        None => None,
    };
    let obj = Obj::new()
        .raw("week", week)
        .raw("season", week % 4)
        .raw("rings", rings)
        .str("seed", &seed)
        .raw("cells", all);
    let obj = obj
        .raw("raised", lots.len())
        .raw("stones", stones)
        .raw("builders", ranked.len())
        .raw("heart_open", stones >= stones_for(all, HEART_SHARE));
    let obj = obj
        .raw("tiers", list(tiers))
        .opt("completed", completed)
        .raw("boards", list(boards));
    Ok(obj.raw("top", list(top)).opt("own", own).end())
}

/// The viewer's week: their place, tiles, stones, cards used, claims, and what they may still claim.
fn me(db: &Connection, head: i64, week: i64, viewer: &str, ranked: &[Builder]) -> Answer {
    let position = ranked.iter().position(|b| b.player == viewer);
    let builder = position.map(|p| &ranked[p]);
    let sql = "SELECT tiers, place, cobbles, block FROM colossus_claims WHERE week = ?1 AND player = ?2 AND block <= ?3
               ORDER BY block, idx";
    let mut statement = db.prepare_cached(sql)?;
    let claims = statement
        .query_map(params![week, viewer, head], |r| {
            Ok([r.get::<_, i64>(0)?, r.get(1)?, r.get(2)?, r.get(3)?])
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let claimed = claims.iter().fold(0, |bits, c| bits | c[0]);
    let top_claimed = claims.iter().any(|c| c[1] != 0);
    let (to_claim, top) = match position {
        Some(p) => (
            tier_cobbles(reached_bits(db, head, week)? & !claimed),
            if top_claimed { 0 } else { top_cobbles(p as i64 + 1) },
        ),
        None => (0, 0),
    };
    let claims = claims.iter().map(|[tiers, place, cobbles, block]| {
        let obj = Obj::new().raw("tiers", tiers).raw("place", place);
        obj.raw("cobbles", cobbles).raw("block", block).end()
    });
    let obj = Obj::new()
        .str("player_id", viewer)
        .opt("place", position.map(|p| p + 1))
        .raw("tiles", builder.map_or(0, |b| b.tiles))
        .raw("stones", builder.map_or(0, |b| b.stones));
    let obj = obj
        .opt("at", builder.map(|b| b.at))
        .raw("used", builder.map_or(0, |b| b.used))
        .raw("claimed", claimed)
        .raw("top_claimed", top_claimed);
    Ok(obj
        .raw("to_claim", to_claim)
        .raw("top_cobbles", top)
        .raw("claims", list(claims))
        .end())
}

/// A page of the week's builders by stones, their count and the viewer's place (null: not given, or no tile).
fn builders_answer(
    db: &Connection,
    head: i64,
    week: i64,
    [limit, offset]: [usize; 2],
    viewer: Option<&str>,
    names: Option<&Resolver>,
) -> Answer {
    site(db, head, week)?;
    let ranked = builders(db, head, week)?;
    let mut entries = Vec::new();
    for (at, b) in ranked.iter().enumerate().skip(offset).take(limit) {
        entries.push(row(db, head, at + 1, b, names)?);
    }
    let own = viewer
        .and_then(|v| ranked.iter().position(|b| b.player == v))
        .map(|at| Obj::new().raw("place", at + 1).raw("stones", ranked[at].stones).end());
    let obj = Obj::new().raw("week", week).raw("builders", ranked.len());
    Ok(obj.raw("entries", list(entries)).opt("own", own).end())
}

/// A board of the week's site at `head`: its counters, its tiles and seals in order (none once compacted); 404 for a
/// board not raised.
fn board_answer(db: &Connection, head: i64, week: i64, board: i64) -> Answer {
    site(db, head, week)?;
    let sql = "SELECT compacted FROM colossus_boards WHERE week = ?1 AND board = ?2 AND block <= ?3";
    let compacted: Option<bool> = db
        .prepare_cached(sql)?
        .query_row(params![week, board, head], |r| r.get(0))
        .optional()?;
    let Some(compacted) = compacted else {
        return Err(Failure::NotFound("board not found"));
    };
    let Some([_, raised, stones, holes, _]) = lots_of(db, head, week)?.into_iter().find(|l| l[0] == board) else {
        return Err(Failure::NotFound("board not found"));
    };
    let size = size_of(board);
    let sql = "SELECT player, card, plan, orientation, x, y, stones, block, time FROM colossus_tiles WHERE week = ?1
               AND board = ?2 AND block <= ?3 ORDER BY block, tx, idx";
    let mut statement = db.prepare_cached(sql)?;
    let tiles = statement.query_map(params![week, board, head], |r| {
        let mut obj = Obj::new().str("player_id", &r.get::<_, String>(0)?);
        for (at, name) in ["card", "plan", "orientation", "x", "y", "stones", "block", "time"]
            .into_iter()
            .enumerate()
        {
            obj = obj.raw(name, r.get::<_, i64>(at + 1)?);
        }
        Ok(obj.end())
    })?;
    let tiles = tiles.collect::<rusqlite::Result<Vec<_>>>()?;
    let sql = "SELECT cell, block FROM colossus_seals WHERE week = ?1 AND board = ?2 AND block <= ?3
               ORDER BY block, cell";
    let mut statement = db.prepare_cached(sql)?;
    let sealed = statement.query_map(params![week, board, head], |r| {
        let cell: i64 = r.get(0)?;
        let obj = Obj::new().raw("x", cell % size).raw("y", cell / size);
        Ok(obj.raw("block", r.get::<_, i64>(1)?).end())
    })?;
    let sealed = sealed.collect::<rusqlite::Result<Vec<_>>>()?;
    let obj = Obj::new()
        .raw("week", week)
        .raw("board", board)
        .raw("size", size)
        .raw("raised", raised);
    let obj = obj
        .raw("stones", stones)
        .raw("holes", holes)
        .raw("compacted", compacted);
    Ok(obj.raw("tiles", list(tiles)).raw("sealed", list(sealed)).end())
}
