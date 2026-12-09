//! The Expedition (#1229, part 4; `expedition.md`, "On chain"): `Voyage`'s week bags and its boards' draws, moves and
//! claims, read by this indexer only into `expedition.sql`. Every event is checked against the contract's rules
//! (`expedition/rules.cairo`, `ration/rules.cairo`): a draw's rations due and the hand they fill, a move's card (held, the
//! bag's plan), its cell (on the map), its total and objectives (a discard's 50 points at most, the bonuses of the
//! objectives a build completes), a claim's tier of the stored total. A disagreement is a halt, so a board's total is the
//! one the contract stores, and the tiers its claims pay. The Expedition has no ranking and no prize by place: the tiers
//! are absolute. Routes: a week (its bag, explorers, objectives and tiers reached, the viewer's board), a board's log, the
//! week's standing by total.

use paved_chain::events::Indexed;
use rusqlite::{Connection, OptionalExtension, Transaction, params};

use crate::api::{BadRequest, Failure, Read, integer, limit_of, parameters};
use crate::fields::{Fields, padded};
use crate::json::{Obj, list};
use crate::names::Resolver;
use crate::players::{U32_MAX, display_name, player_id};
use crate::store::{Error, Result};

/// `KIND_EXPEDITION` of `schedule/clock.cairo`: the bags' kind.
pub const KIND: i64 = 3;
/// The ration (`rules::RATION`): 6 cards a day, a hand of 12, a bag of 42.
const DAILY: i64 = 6;
const CAP: i64 = 12;
const BAG: i64 = 42;
/// The days of a week, and the plan codes of the shipped plans (`ration::rules`: 1 to 19).
const DAYS: u64 = 7;
const PLANS: u64 = 19;
/// The points a discard takes, at most the total (`rules::DISCARD_POINTS`).
const DISCARD: i64 = 50;
/// The bonuses of the objectives, by bit (`maps::near`, `LANDMARK_BONUS`): the crossroads, the ruin, the villages, the
/// season's landmark.
const BONUS: [i64; 4] = [300, 600, 900, 1_500];
/// The map's cells (`rules::MIN_X` to `MAX_Y`): 11 by 12 around the camp at `CENTER`.
const CENTER: i64 = 0x7fff_ffff;
const X: std::ops::RangeInclusive<i64> = CENTER - 5..=CENTER + 5;
const Y: std::ops::RangeInclusive<i64> = CENTER - 4..=CENTER + 7;
/// The tiers' thresholds and Cobbles (`rules::tier_of`): Scout, Pathfinder, Explorer, Cartographer.
const TIERS: [(i64, i64); 4] = [(4_000, 20), (6_000, 40), (8_000, 70), (10_000, 100)];

type Answer = std::result::Result<String, Failure>;

/// `rules::tier_of`: the highest tier (1 to 4) a total reaches and its Cobbles, `(0, 0)` under the first.
pub fn tier_of(total: i64) -> (i64, i64) {
    let reached = TIERS.iter().rposition(|(score, _)| total >= *score);
    reached.map_or((0, 0), |t| (t as i64 + 1, TIERS[t].1))
}

/// The bonuses of the objectives `done` (bit `i` for objective `i`).
pub fn bonus_of(done: i64) -> i64 {
    (0..4).filter(|i| done & (1 << i) != 0).map(|i| BONUS[i]).sum()
}

/// The plan code of card `card` of a packed bag (`rules::plan_of`): 5 bits each from the low bits of each 128-bit half,
/// 25 cards in the low one.
pub fn plan_of(bag: &str, card: i64) -> i64 {
    let digits = padded(bag);
    let half = |range: std::ops::Range<usize>| u128::from_str_radix(&digits[range], 16).unwrap_or(0);
    let (high, low) = (half(2..34), half(34..66));
    let (word, at) = if card < 25 { (low, card) } else { (high, card - 25) };
    ((word >> (5 * at)) & 0x1f) as i64
}

/// The decoder's rules: a day of the week, a hand of the bag's cards, a draw of a full hand at most, a card of the bag,
/// an orientation, a plan code, the four objectives, a tier and its Cobbles, a bag of 42 cards of shipped plans.
pub fn decode(
    event: Indexed,
    key: impl Fn(usize) -> u64,
    datum: impl Fn(usize) -> u64,
    data: &[String],
) -> std::result::Result<(), String> {
    match event {
        Indexed::BagDrawn if key(1) as i64 != KIND => Err(format!("kind {}, Voyage draws the Expedition's", key(1))),
        Indexed::BagDrawn => {
            let bag = data.first().map_or("0x0", String::as_str);
            let codes: Vec<i64> = (0..50).map(|c| plan_of(bag, c)).collect();
            let bad = codes[..BAG as usize].iter().any(|&c| c == 0 || c as u64 > PLANS);
            match bad || codes[BAG as usize..].iter().any(|&c| c != 0) {
                true => Err(format!("bag {bag}: not 42 cards of plans 1 to {PLANS}")),
                false => Ok(()),
            }
        }
        Indexed::ExpeditionDrawn if datum(1) >= DAYS || datum(2) >> BAG != 0 || datum(3) as i64 > CAP => {
            Err(format!("day {}, hand {:#x}, drawn {}", datum(1), datum(2), datum(3)))
        }
        Indexed::ExpeditionPlayed
            if datum(0) as i64 >= BAG || datum(2) > 4 || !(1..=PLANS).contains(&datum(1)) || datum(6) >= 16 =>
        {
            Err(format!(
                "card {}, plan {}, orientation {}, done {}",
                datum(0),
                datum(1),
                datum(2),
                datum(6)
            ))
        }
        Indexed::ExpeditionClaimed
            if !(1..=4).contains(&datum(0)) || TIERS[datum(0) as usize - 1].1 != datum(1) as i64 =>
        {
            Err(format!("tier {}, {} cobbles", datum(0), datum(1)))
        }
        _ => Ok(()),
    }
}

/// A board as it stands: its game, its last day drawn (-1 before), the cards held, the cards gone from the bag, the
/// cards ever held, its moves, its total and objectives.
struct Board {
    game_id: i64,
    last: i64,
    held: i64,
    gone: i64,
    seen: i64,
    moves: i64,
    total: i64,
    done: i64,
}

/// `player`'s board of `week` from its rows; None before its first draw.
fn board(tx: &Transaction<'_>, week: i64, player: &str) -> rusqlite::Result<Option<Board>> {
    let sql = "SELECT game_id FROM expedition_boards WHERE week = ?1 AND player = ?2";
    let Some(game_id) = tx.query_row(sql, params![week, player], |r| r.get(0)).optional()? else {
        return Ok(None);
    };
    let mut b = Board {
        game_id,
        last: -1,
        held: 0,
        gone: 0,
        seen: 0,
        moves: 0,
        total: 0,
        done: 0,
    };
    let sql =
        "SELECT day, hand, drawn + lost, moves FROM expedition_draws WHERE week = ?1 AND player = ?2 ORDER BY day";
    let mut drawn_after = 0;
    let mut statement = tx.prepare_cached(sql)?;
    let rows = statement.query_map(params![week, player], |r| {
        Ok([r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?])
    })?;
    for row in rows {
        let [day, hand, count, moves]: [i64; 4] = row?;
        (b.last, b.held, b.seen, b.gone, drawn_after) = (day, hand, b.seen | hand, b.gone + count, moves);
    }
    let sql = "SELECT n, card, total, done FROM expedition_moves WHERE week = ?1 AND player = ?2 ORDER BY n";
    let mut statement = tx.prepare_cached(sql)?;
    let rows = statement.query_map(params![week, player], |r| {
        Ok([r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?])
    })?;
    for row in rows {
        let [n, card, total, done]: [i64; 4] = row?;
        if n > drawn_after {
            b.held &= !(1 << card);
        }
        (b.moves, b.total, b.done) = (n, total, done);
    }
    Ok(Some(b))
}

/// Applies a Voyage event (`apply::event`) at `[block, tx, idx]`: each one checked against the contract's rules.
pub(crate) fn apply(tx: &Transaction<'_>, f: &Fields, event: Indexed, [at, t, i]: [i64; 3]) -> Result<()> {
    let (week, player) = (f.int("period"), f.padded("player_id"));
    let halt = |why: String| {
        Err(Error::Halt(format!(
            "{} of {player} in block {at}: week {week}, {why}",
            event.name()
        )))
    };
    if event == Indexed::BagDrawn {
        let sql = "INSERT INTO expedition_bags (block, kind, week, bag) VALUES (?1, ?2, ?3, ?4)";
        if tx
            .execute(sql, params![at, f.int("kind"), week, f.padded("bag")])
            .is_err()
        {
            return halt("its bag drawn already".into());
        }
        return Ok(());
    }
    let found = board(tx, week, &player)?;
    match (event, found) {
        (Indexed::ExpeditionDrawn, found) => {
            let sql = "SELECT 1 FROM expedition_bags WHERE kind = ?1 AND week = ?2";
            let bag = tx.query_row(sql, params![KIND, week], |_| Ok(())).optional()?;
            let game_id = f.int("game_id");
            let b = match found {
                Some(b) => b,
                None => {
                    let sql = "INSERT INTO expedition_boards (block, tx, idx, week, player, game_id)
                               VALUES (?1, ?2, ?3, ?4, ?5, ?6)";
                    tx.execute(sql, params![at, t, i, week, player, game_id])?;
                    board(tx, week, &player)?.ok_or_else(|| Error::Halt("a board not written".into()))?
                }
            };
            let [day, hand, drawn, lost] = ["day", "hand", "drawn", "lost"].map(|n| f.int(n));
            // `rules::due`: the days since the last drawn, 6 cards each, at most the bag's cards left; the hand's room
            let due = ((day - b.last) * DAILY).min(BAG - b.gone);
            let room = CAP - i64::from(b.held.count_ones());
            let new = hand & !b.held;
            let expected = (due.min(room), due - due.min(room));
            if bag.is_none() || game_id != b.game_id || day <= b.last {
                return halt(format!(
                    "day {day} of game {game_id}: no bag, another game, or drawn already"
                ));
            }
            if (drawn, lost) != expected
                || hand & b.held != b.held
                || new & b.seen != 0
                || new.count_ones() as i64 != drawn
            {
                return halt(format!(
                    "drawn {drawn}, lost {lost}, hand {hand:#x}; the board gives {expected:?} on {:#x}",
                    b.held
                ));
            }
            let sql = "INSERT INTO expedition_draws (block, week, player, day, hand, drawn, lost, moves)
                       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)";
            tx.execute(sql, params![at, week, player, day, hand, drawn, lost, b.moves])?;
        }
        (Indexed::ExpeditionPlayed, Some(b)) => {
            let [card, plan, orientation, x, y, total, done] =
                ["card", "plan", "orientation", "x", "y", "total", "done"].map(|n| f.int(n));
            let sql = "SELECT bag FROM expedition_bags WHERE kind = ?1 AND week = ?2";
            let bag: Option<String> = tx.query_row(sql, params![KIND, week], |r| r.get(0)).optional()?;
            let fresh = done & !b.done;
            let fits = match orientation {
                0 => total == b.total - b.total.min(DISCARD) && done == b.done,
                _ => X.contains(&x) && Y.contains(&y) && done & b.done == b.done && total >= b.total + bonus_of(fresh),
            };
            let bag_plan = bag.map_or(0, |bag| plan_of(&bag, card));
            if b.held & (1 << card) == 0 || plan != bag_plan || !fits {
                return halt(format!(
                    "card {card} (plan {plan}, the bag's {bag_plan}) at ({x}, {y}): total {total}, done {done}; the \
                     board holds {:#x}, total {}, done {}",
                    b.held, b.total, b.done
                ));
            }
            let sql = "INSERT INTO expedition_moves (block, tx, idx, week, player, n, card, plan, orientation, x, y,
                       total, done) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)";
            let row = params![
                at,
                t,
                i,
                week,
                player,
                b.moves + 1,
                card,
                plan,
                orientation,
                x,
                y,
                total,
                done
            ];
            tx.execute(sql, row)?;
        }
        (_, Some(b)) => {
            let given = (f.int("tier"), f.int("cobbles"));
            let sql = "INSERT INTO expedition_claims (block, week, player, tier, cobbles) VALUES (?1, ?2, ?3, ?4, ?5)";
            if given != tier_of(b.total) || tx.execute(sql, params![at, week, player, given.0, given.1]).is_err() {
                return halt(format!(
                    "{given:?}; the total {} gives {:?}, or claimed already",
                    b.total,
                    tier_of(b.total)
                ));
            }
        }
        (_, None) => return halt("no board".into()),
    }
    Ok(())
}

/// Compacts the weeks over at `floor`, those whose next week's bag is drawn at or below it (no rewind reaches them, and
/// the contract takes no draw or move for them): each board keeps its last move, which holds its final total and
/// objectives; its draws and other moves are deleted. Its bag, its boards and the claims stay, and every route answers
/// as before but a board's log, which then holds that last move only.
pub fn prune(db: &Connection, floor: i64) -> rusqlite::Result<usize> {
    let over = "EXISTS (SELECT 1 FROM expedition_bags b WHERE b.kind = ?2 AND b.week > d.week AND b.block <= ?1)";
    let draws = db.execute(
        &format!("DELETE FROM expedition_draws AS d WHERE {over}"),
        [floor, KIND],
    )?;
    let sql = format!(
        "DELETE FROM expedition_moves AS d WHERE {over} AND EXISTS (SELECT 1 FROM expedition_moves o WHERE
         o.week = d.week AND o.player = d.player AND o.n > d.n)"
    );
    Ok(draws + db.execute(&sql, [floor, KIND])?)
}

/// The read of `/v1/expedition/weeks/{week}`, `.../players/{player}` or `.../standing`.
pub fn route(parts: &[&str], query: &str) -> std::result::Result<Option<Read>, BadRequest> {
    let at = |value: u64| i64::try_from(value).unwrap_or(i64::MAX);
    let week = |w: &str| integer(Some(w), "week", 0, U32_MAX).map(|w| w as i64);
    Ok(Some(match parts {
        ["", "v1", "expedition", "weeks", w] => {
            let p = parameters(query, &[], &["viewer"])?;
            let (week, viewer) = (week(w)?, p.get("viewer").map(|v| player_id(v)).transpose()?);
            Box::new(move |db, served, _| week_answer(db, at(served.number), week, viewer.as_deref()))
        }
        ["", "v1", "expedition", "weeks", w, "players", player] => {
            parameters(query, &[], &[])?;
            let (week, player) = (week(w)?, player_id(player)?);
            Box::new(move |db, served, _| board_answer(db, at(served.number), week, &player))
        }
        ["", "v1", "expedition", "weeks", w, "standing"] => {
            let p = parameters(query, &[], &["limit", "offset", "viewer"])?;
            let limit = limit_of(p.get("limit").map(String::as_str))? as usize;
            let offset = p
                .get("offset")
                .map_or(Ok(0), |o| integer(Some(o), "offset", 0, U32_MAX))? as usize;
            let (week, viewer) = (week(w)?, p.get("viewer").map(|v| player_id(v)).transpose()?);
            Box::new(move |db, served, names| {
                standing(db, at(served.number), week, [limit, offset], viewer.as_deref(), names)
            })
        }
        _ => return Ok(None),
    }))
}

/// A board of a week at `head`: its player, game, moves, total and objectives.
struct Row {
    player: String,
    game_id: i64,
    moves: i64,
    total: i64,
    done: i64,
}

/// The week's boards at `head`, in the standing's order: the higher total first, then the one that played its last move
/// (or opened, with none) first, then the lower player id. No prize depends on it: the tiers are absolute.
fn boards(db: &Connection, head: i64, week: i64) -> rusqlite::Result<Vec<Row>> {
    let sql = "WITH m AS (SELECT player, n, total, done, block, tx, idx, row_number() OVER (PARTITION BY player
               ORDER BY n DESC) AS r FROM expedition_moves WHERE week = ?1 AND block <= ?2)
               SELECT b.player, b.game_id, coalesce(m.n, 0), coalesce(m.total, 0), coalesce(m.done, 0)
               FROM expedition_boards b LEFT JOIN m ON m.player = b.player AND m.r = 1 WHERE b.week = ?1 AND b.block <= ?2
               ORDER BY coalesce(m.total, 0) DESC, coalesce(m.block, b.block), coalesce(m.tx, b.tx),
               coalesce(m.idx, b.idx), b.player";
    let mut statement = db.prepare_cached(sql)?;
    let rows = statement.query_map([week, head], |r| {
        Ok(Row {
            player: r.get(0)?,
            game_id: r.get(1)?,
            moves: r.get(2)?,
            total: r.get(3)?,
            done: r.get(4)?,
        })
    })?;
    rows.collect()
}

/// `player`'s claim of `week` at `head` as JSON.
fn claim(db: &Connection, head: i64, week: i64, player: &str) -> rusqlite::Result<Option<String>> {
    let sql = "SELECT tier, cobbles, block FROM expedition_claims WHERE week = ?1 AND player = ?2 AND block <= ?3";
    let row = |r: &rusqlite::Row| {
        let obj = Obj::new().raw("tier", r.get::<_, i64>(0)?);
        Ok(obj
            .raw("cobbles", r.get::<_, i64>(1)?)
            .raw("block", r.get::<_, i64>(2)?)
            .end())
    };
    db.prepare_cached(sql)?
        .query_row(params![week, player, head], row)
        .optional()
}

/// The week: its season, its bag (null before its first draw), its explorers, how many completed each objective and
/// reached each tier (its highest), the claims, the viewer's board.
fn week_answer(db: &Connection, head: i64, week: i64, viewer: Option<&str>) -> Answer {
    let sql = "SELECT bag FROM expedition_bags WHERE kind = ?1 AND week = ?2 AND block <= ?3";
    let bag: Option<String> = db
        .prepare_cached(sql)?
        .query_row(params![KIND, week, head], |r| r.get(0))
        .optional()?;
    let bag = bag.map(|bag| list((0..BAG).map(|c| plan_of(&bag, c).to_string())));
    let rows = boards(db, head, week)?;
    let (mut objectives, mut tiers) = ([0; 4], [0; 4]);
    for row in &rows {
        (0..4)
            .filter(|i| row.done & (1 << i) != 0)
            .for_each(|i| objectives[i] += 1);
        let (tier, _) = tier_of(row.total);
        (1..=tier).for_each(|t| tiers[t as usize - 1] += 1);
    }
    let sql = "SELECT count(*) FROM expedition_claims WHERE week = ?1 AND block <= ?2";
    let claims: i64 = db.prepare_cached(sql)?.query_row([week, head], |r| r.get(0))?;
    let own = match viewer.and_then(|v| rows.iter().find(|r| r.player == v)) {
        Some(row) => {
            let (tier, cobbles) = tier_of(row.total);
            let obj = Obj::new()
                .str("player_id", &row.player)
                .raw("game_id", row.game_id)
                .raw("moves", row.moves);
            let obj = obj.raw("total", row.total).raw("done", row.done).raw("tier", tier);
            Some(
                obj.raw("cobbles", cobbles)
                    .opt("claim", claim(db, head, week, &row.player)?)
                    .end(),
            )
        }
        None => None,
    };
    let obj = Obj::new()
        .raw("week", week)
        .raw("season", week % 4)
        .opt("bag", bag)
        .raw("explorers", rows.len());
    let obj = obj
        .raw("objectives", list(objectives.map(|c: i64| c.to_string())))
        .raw("tiers", list(tiers.map(|c: i64| c.to_string())));
    Ok(obj.raw("claims", claims).opt("own", own).end())
}

/// `player`'s board of `week` at `head`: its draws and moves (once the week is compacted, its last move only), its claim;
/// 404 for no board.
fn board_answer(db: &Connection, head: i64, week: i64, player: &str) -> Answer {
    let sql = "SELECT game_id FROM expedition_boards WHERE week = ?1 AND player = ?2 AND block <= ?3";
    let game_id: Option<i64> = db
        .prepare_cached(sql)?
        .query_row(params![week, player, head], |r| r.get(0))
        .optional()?;
    let Some(game_id) = game_id else {
        return Err(Failure::NotFound("board not found"));
    };
    let sql = "SELECT day, hand, drawn, lost, block FROM expedition_draws WHERE week = ?1 AND player = ?2
               AND block <= ?3 ORDER BY day";
    let mut statement = db.prepare_cached(sql)?;
    let draws = statement.query_map(params![week, player, head], |r| {
        let obj = Obj::new()
            .raw("day", r.get::<_, i64>(0)?)
            .raw("hand", r.get::<_, i64>(1)?);
        let obj = obj.raw("drawn", r.get::<_, i64>(2)?).raw("lost", r.get::<_, i64>(3)?);
        Ok(obj.raw("block", r.get::<_, i64>(4)?).end())
    })?;
    let draws = draws.collect::<rusqlite::Result<Vec<_>>>()?;
    let sql = "SELECT n, card, plan, orientation, x, y, total, done, block FROM expedition_moves WHERE week = ?1
               AND player = ?2 AND block <= ?3 ORDER BY n";
    let mut statement = db.prepare_cached(sql)?;
    let moves = statement.query_map(params![week, player, head], |r| {
        let names = ["n", "card", "plan", "orientation", "x", "y", "total", "done", "block"];
        let mut obj = Obj::new();
        for (at, name) in names.into_iter().enumerate() {
            obj = obj.raw(name, r.get::<_, i64>(at)?);
        }
        Ok(obj.end())
    })?;
    let moves = moves.collect::<rusqlite::Result<Vec<_>>>()?;
    let obj = Obj::new()
        .raw("week", week)
        .str("player_id", player)
        .raw("game_id", game_id)
        .raw("compacted", draws.is_empty());
    let obj = obj.raw("draws", list(draws)).raw("moves", list(moves));
    Ok(obj.opt("claim", claim(db, head, week, player)?).end())
}

/// A page of the week's standing, its explorers and the viewer's place (null: not given, or no board).
fn standing(
    db: &Connection,
    head: i64,
    week: i64,
    [limit, offset]: [usize; 2],
    viewer: Option<&str>,
    names: Option<&Resolver>,
) -> Answer {
    let rows = boards(db, head, week)?;
    let mut entries = Vec::new();
    for (at, row) in rows.iter().enumerate().skip(offset).take(limit) {
        let obj = Obj::new()
            .raw("place", at + 1)
            .str("player_id", &row.player)
            .raw("name", display_name(db, head, &row.player, names)?);
        entries.push(
            obj.raw("total", row.total)
                .raw("done", row.done)
                .raw("tier", tier_of(row.total).0)
                .end(),
        );
    }
    let own = viewer
        .and_then(|v| rows.iter().position(|r| r.player == v))
        .map(|at| Obj::new().raw("place", at + 1).raw("total", rows[at].total).end());
    let obj = Obj::new().raw("week", week).raw("explorers", rows.len());
    Ok(obj.raw("entries", list(entries)).opt("own", own).end())
}
