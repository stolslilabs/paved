//! The Masterpiece (#1229, part 5; `masterpiece.md`, "On chain"): `Masterpiece`'s days' cards and its boards' opens,
//! moves and claims, read by this indexer only into `masterpiece.sql`. Every event is checked against the contract's rules
//! (`masterpiece/rules.cairo`, `masterpiece/histogram.cairo`): a day's cards drawn once, a board's days opened in order,
//! the card in hand (one of the first day opened with a card left, never taken before), a move's plan (the day's card),
//! its masterpiece (kept by a discard, never worse after a build), its score (50 a discard off) and bucket, a claim's place
//! (1 plus the counted boards of the buckets above, as the histogram gives it) and tier. A disagreement is a halt, so a
//! board's score is the one the contract stores, and the tiers its claims pay. The engine's points are not recomputed.
//! Routes: a week (its kind, its boards, the tiers' bars, the best, the viewer's board), the ranking of the counted boards,
//! a board's log.

use paved_chain::events::Indexed;
use rusqlite::{Connection, OptionalExtension, Transaction, params};

use crate::api::{BadRequest, Failure, Read, integer, limit_of, parameters};
use crate::expedition::plan_of;
use crate::fields::Fields;
use crate::json::{Obj, list};
use crate::names::Resolver;
use crate::players::{U32_MAX, display_name, player_id};
use crate::store::{Error, Result};

/// `KIND_MASTERPIECE` of `schedule/clock.cairo`: the days' cards' kind.
pub const KIND: i64 = 4;
/// The cards of a day, the days of a week (`rules::DAILY`, `DAYS`).
const DAILY: i64 = 12;
const DAYS: i64 = 7;
/// The plan codes of the shipped plans (1 to 19), the smallest counted masterpiece (`rules::FLOOR`), a discard's points.
const PLANS: i64 = 19;
const FLOOR: i64 = 8;
const DISCARD: i64 = 50;
/// The histogram's buckets (`rules::BUCKETS`) and its first bound (`FIRST_BOUND`).
const BUCKETS: usize = 96;
const FIRST_BOUND: i64 = 400;

type Answer = std::result::Result<String, Failure>;

/// The bounds of buckets 1 to 95 (`rules::BOUNDS`): 400, then each `bound / 20` more than the one before.
fn bounds() -> [i64; BUCKETS - 1] {
    let mut out = [0; BUCKETS - 1];
    let mut bound = FIRST_BOUND;
    for slot in &mut out {
        *slot = bound;
        bound += bound / 20;
    }
    out
}

/// `rules::bucket_of`: the count of bounds at most `score` (0 under 400), at most 95.
pub fn bucket_of(score: i64) -> i64 {
    bounds().iter().filter(|&&bound| bound <= score).count() as i64
}

/// `rules::bound_of`: the lowest score of `bucket` (0 for bucket 0).
pub fn bound_of(bucket: i64) -> i64 {
    match bucket {
        0 => 0,
        b => bounds()[(b as usize - 1).min(BUCKETS - 2)],
    }
}

/// `rules::tier_of`: the tier of `place` (1 first) among `counted` boards and its Cobbles, `(0, 0)` outside.
pub fn tier_of(place: i64, counted: i64) -> (i64, i64) {
    match place {
        p if p < 1 || p > counted => (0, 0),
        p if p <= (counted + 99) / 100 => (5, 300),
        p if p <= (counted + 19) / 20 => (4, 150),
        p if p <= (counted + 4) / 5 => (3, 60),
        p if p <= (counted + 1) / 2 => (2, 20),
        _ => (1, 5),
    }
}

/// The last place of each tier (5 first), the shares of `counted` rounded up (`masterpieceTierPlaces`).
fn last_places(counted: i64) -> [(i64, i64); 5] {
    [
        (5, (counted + 99) / 100),
        (4, (counted + 19) / 20),
        (3, (counted + 4) / 5),
        (2, (counted + 1) / 2),
        (1, counted),
    ]
}

/// `rules::kind_of`: the week's kind, the engine's category (the city, the road, the crowned wonder, the forest in turn).
pub fn kind_of(week: i64) -> i64 {
    [3, 2, 5, 1][week.rem_euclid(4) as usize]
}

/// `rules::score_of`: the points less 50 a discard, never under 0.
pub fn score_of(points: i64, discards: i64) -> i64 {
    (points - DISCARD * discards).max(0)
}

/// `rules::better`: more points, or as many and larger (a size of 0: none).
fn better(points: i64, size: i64, best_points: i64, best_size: i64) -> bool {
    best_size == 0 || points > best_points || (points == best_points && size > best_size)
}

/// The bucket a board of `size` and `score` holds, plus 1; 0 when the ranking does not count it.
pub fn bucket_plus(size: i64, score: i64) -> i64 {
    if size >= FLOOR { 1 + bucket_of(score) } else { 0 }
}

/// The bit of card `hand` (`1 + 12 d + c`) among a board's 84 cards.
fn bit(hand: i64) -> u128 {
    if hand > 0 { 1 << (hand - 1) } else { 0 }
}

/// Whether `hand` is the card `rules::next_card` may take: one of the first day opened (of `opened`) with a card not
/// `gone`, not gone itself; 0 when every card of the days opened is gone. The pick within the day is the board's seed's,
/// which no event gives.
fn next_ok(gone: u128, opened: i64, hand: i64) -> bool {
    let first = (0..opened).find(|d| (gone >> (DAILY * d)) & 0xfff != 0xfff);
    match first {
        None => hand == 0,
        Some(day) => hand != 0 && (hand - 1) / DAILY == day && gone & bit(hand) == 0,
    }
}

/// The decoder's rules: the kind and the day of a day's cards, twelve cards of shipped plans in plan code order, a day
/// and a card in hand of the week, a move's orientation, plan and bucket (of its size and score), a claim's tier of its
/// place.
pub fn decode(
    event: Indexed,
    key: impl Fn(usize) -> u64,
    datum: impl Fn(usize) -> u64,
    data: &[String],
) -> std::result::Result<(), String> {
    let int = |v: u64| i64::try_from(v).unwrap_or(i64::MAX);
    match event {
        Indexed::DayBagDrawn if int(key(1)) != KIND || int(key(3)) >= DAYS => Err(format!(
            "kind {}, day {}: Masterpiece draws its days' cards",
            key(1),
            key(3)
        )),
        Indexed::DayBagDrawn => {
            let cards = data.first().map_or("0x0", String::as_str);
            let codes: Vec<i64> = (0..50).map(|c| plan_of(cards, c)).collect();
            let day = &codes[..DAILY as usize];
            let shipped = day.iter().all(|&c| (1..=PLANS).contains(&c)) && day.windows(2).all(|w| w[0] <= w[1]);
            match shipped && codes[DAILY as usize..].iter().all(|&c| c == 0) {
                true => Ok(()),
                false => Err(format!(
                    "cards {cards}: not 12 cards of plans 1 to {PLANS} in plan code order"
                )),
            }
        }
        Indexed::MasterpieceOpened if int(datum(1)) >= DAYS || int(datum(2)) > DAYS * DAILY => {
            Err(format!("day {}, hand {}", datum(1), datum(2)))
        }
        Indexed::MasterpiecePlayed => {
            let [plan, orientation, _, _, points, size, score, bucket, hand] = std::array::from_fn(|n| int(datum(n)));
            let expected = bucket_plus(size, score);
            if orientation > 4 || !(1..=PLANS).contains(&plan) || hand > DAYS * DAILY || score > points {
                return Err(format!(
                    "plan {plan}, orientation {orientation}, hand {hand}, score {score} of {points} points"
                ));
            }
            if (size == 0 && points != 0) || bucket != expected {
                return Err(format!(
                    "size {size}, {points} points, score {score}, bucket {bucket}; the rules give bucket {expected}"
                ));
            }
            Ok(())
        }
        Indexed::MasterpieceClaimed => {
            let [place, counted, tier, cobbles] = std::array::from_fn(|n| int(datum(n)));
            match tier != 0 && tier_of(place, counted) == (tier, cobbles) {
                true => Ok(()),
                false => Err(format!(
                    "place {place} of {counted}: tier {tier}, {cobbles} cobbles; the rules give {:?}",
                    tier_of(place, counted)
                )),
            }
        }
        _ => Ok(()),
    }
}

/// A board as it stands: its game, the days opened (the last plus 1), the card in hand, the cards gone (taken into the
/// hand), its moves, discards, masterpiece and bucket.
#[derive(Default)]
struct Board {
    game_id: i64,
    opened: i64,
    hand: i64,
    gone: u128,
    moves: i64,
    discards: i64,
    points: i64,
    size: i64,
    bucket: i64,
}

/// `player`'s board of `week` from its rows; None before its first open.
fn board(tx: &Transaction<'_>, week: i64, player: &str) -> rusqlite::Result<Option<Board>> {
    let sql = "SELECT game_id FROM masterpiece_boards WHERE week = ?1 AND player = ?2";
    let Some(game_id) = tx.query_row(sql, params![week, player], |r| r.get(0)).optional()? else {
        return Ok(None);
    };
    let mut b = Board {
        game_id,
        ..Board::default()
    };
    // The hand of the last open, and the moves before it
    let mut opened_after = (-1, 0);
    let sql = "SELECT day, hand, moves FROM masterpiece_opens WHERE week = ?1 AND player = ?2 ORDER BY day";
    let mut statement = tx.prepare_cached(sql)?;
    let rows = statement.query_map(params![week, player], |r| Ok([r.get(0)?, r.get(1)?, r.get(2)?]))?;
    for row in rows {
        let [day, hand, moves]: [i64; 3] = row?;
        (b.opened, b.gone, opened_after) = (day + 1, b.gone | bit(hand), (moves, hand));
    }
    let sql = "SELECT n, hand, points, size, discards, bucket FROM masterpiece_moves WHERE week = ?1 AND player = ?2
               ORDER BY n";
    let mut statement = tx.prepare_cached(sql)?;
    let rows = statement.query_map(params![week, player], |r| {
        Ok([r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?])
    })?;
    for row in rows {
        let [n, hand, points, size, discards, bucket]: [i64; 6] = row?;
        (b.moves, b.hand, b.gone) = (n, hand, b.gone | bit(hand));
        (b.points, b.size, b.discards, b.bucket) = (points, size, discards, bucket);
    }
    // An open after the last move holds the hand
    if opened_after.0 >= b.moves {
        b.hand = opened_after.1;
    }
    Ok(Some(b))
}

/// Applies a Masterpiece event (`apply::event`) at `[block, tx, idx]`: each one checked against the contract's rules.
pub(crate) fn apply(tx: &Transaction<'_>, f: &Fields, event: Indexed, [at, t, i]: [i64; 3]) -> Result<()> {
    let (week, player) = (f.int("period"), f.padded("player_id"));
    let halt = |why: String| {
        Err(Error::Halt(format!(
            "{} of {player} in block {at}: week {week}, {why}",
            event.name()
        )))
    };
    if event == Indexed::DayBagDrawn {
        let sql = "INSERT INTO masterpiece_days (block, week, day, cards) VALUES (?1, ?2, ?3, ?4)";
        if tx
            .execute(sql, params![at, week, f.int("day"), f.padded("bag")])
            .is_err()
        {
            return halt(format!("day {}: its cards drawn already", f.int("day")));
        }
        return Ok(());
    }
    // A claim is made once the week is over: no board of it moves after one
    let sql = "SELECT 1 FROM masterpiece_claims WHERE week = ?1";
    if event != Indexed::MasterpieceClaimed && tx.query_row(sql, [week], |_| Ok(())).optional()?.is_some() {
        return halt("the week is claimed, so over".into());
    }
    let found = board(tx, week, &player)?;
    let day_cards = |day: i64| -> rusqlite::Result<Option<String>> {
        let sql = "SELECT cards FROM masterpiece_days WHERE week = ?1 AND day = ?2";
        tx.query_row(sql, params![week, day], |r| r.get(0)).optional()
    };
    match (event, found) {
        (Indexed::MasterpieceOpened, found) => {
            let [game_id, day, hand] = ["game_id", "day", "hand"].map(|n| f.int(n));
            let b = match found {
                Some(b) => b,
                None => {
                    let sql = "INSERT INTO masterpiece_boards (block, tx, idx, week, player, game_id)
                               VALUES (?1, ?2, ?3, ?4, ?5, ?6)";
                    tx.execute(sql, params![at, t, i, week, player, game_id])?;
                    Board {
                        game_id,
                        ..Board::default()
                    }
                }
            };
            let sql = "SELECT count(*) FROM masterpiece_days WHERE week = ?1 AND day <= ?2";
            let drawn: i64 = tx.query_row(sql, params![week, day], |r| r.get(0))?;
            if game_id != b.game_id || day < b.opened || drawn != day + 1 {
                return halt(format!(
                    "day {day} of game {game_id}: another game, opened already, or {drawn} days' cards drawn"
                ));
            }
            let fits = match b.hand {
                0 => next_ok(b.gone, day + 1, hand),
                held => hand == held,
            };
            if !fits {
                return halt(format!(
                    "hand {hand}; the board holds {} with {:#x} gone",
                    b.hand, b.gone
                ));
            }
            let sql =
                "INSERT INTO masterpiece_opens (block, week, player, day, hand, moves) VALUES (?1, ?2, ?3, ?4, ?5, ?6)";
            tx.execute(sql, params![at, week, player, day, hand, b.moves])?;
        }
        (Indexed::MasterpiecePlayed, Some(b)) => {
            let [plan, orientation, x, y, points, size, score, bucket, hand] = [
                "plan",
                "orientation",
                "x",
                "y",
                "points",
                "size",
                "score",
                "bucket",
                "hand",
            ]
            .map(|n| f.int(n));
            if b.hand == 0 {
                return halt("no card in hand".into());
            }
            let card = b.hand - 1;
            let given = day_cards(card / DAILY)?.map_or(0, |cards| plan_of(&cards, card % DAILY));
            let discards = b.discards + i64::from(orientation == 0);
            let kept = (points, size) == (b.points, b.size);
            let piece = kept || (orientation != 0 && size != 0 && better(points, size, b.points, b.size));
            if plan != given || !piece || score != score_of(points, discards) {
                return halt(format!(
                    "card {} (plan {plan}, the day's {given}): {points} points, size {size}, score {score}; the board \
                     holds {} points, size {}, {} discards",
                    b.hand, b.points, b.size, b.discards
                ));
            }
            if !next_ok(b.gone | bit(b.hand), b.opened, hand) {
                return halt(format!(
                    "next hand {hand}; {:#x} gone of {} days opened",
                    b.gone, b.opened
                ));
            }
            let sql = "INSERT INTO masterpiece_moves (block, tx, idx, week, player, n, card, plan, orientation, x, y,
                       points, size, discards, score, bucket, hand)
                       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17)";
            let row = params![
                at,
                t,
                i,
                week,
                player,
                b.moves + 1,
                b.hand,
                plan,
                orientation,
                x,
                y,
                points,
                size,
                discards,
                score,
                bucket,
                hand
            ];
            tx.execute(sql, row)?;
        }
        (_, Some(b)) => {
            let [place, counted, tier, cobbles] = ["place", "counted", "tier", "cobbles"].map(|n| f.int(n));
            let sql = "WITH m AS (SELECT bucket, row_number() OVER (PARTITION BY player ORDER BY n DESC) AS r
                       FROM masterpiece_moves WHERE week = ?1)
                       SELECT coalesce(sum(bucket > ?2), 0), coalesce(sum(bucket != 0), 0) FROM m WHERE r = 1";
            let (above, total): (i64, i64) =
                tx.query_row(sql, params![week, b.bucket], |r| Ok((r.get(0)?, r.get(1)?)))?;
            let sql = "INSERT INTO masterpiece_claims (block, week, player, place, counted, tier, cobbles)
                       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)";
            if b.bucket == 0
                || (place, counted) != (above + 1, total)
                || tx
                    .execute(sql, params![at, week, player, place, counted, tier, cobbles])
                    .is_err()
            {
                return halt(format!(
                    "place {place} of {counted}; the histogram gives {} of {total} for bucket {}, or claimed already",
                    above + 1,
                    b.bucket
                ));
            }
        }
        (_, None) => return halt("no board".into()),
    }
    Ok(())
}

/// Compacts the weeks over at `floor`, those with a later week's cards drawn at or below it (no rewind reaches them, and
/// the contract takes no open or move for them): each board keeps its last open and its last move, which hold its days
/// opened, its card in hand and its final masterpiece, score and bucket; its other opens and moves are deleted and the
/// board is marked `compacted`. The days' cards, the boards and the claims stay, and every route answers as before but a
/// board's log.
pub fn prune(db: &Connection, floor: i64) -> rusqlite::Result<usize> {
    let over = "EXISTS (SELECT 1 FROM masterpiece_days l WHERE l.week > d.week AND l.block <= ?1)";
    let opens = format!(
        "DELETE FROM masterpiece_opens AS d WHERE {over} AND EXISTS (SELECT 1 FROM masterpiece_opens o WHERE
         o.week = d.week AND o.player = d.player AND o.day > d.day)"
    );
    let moves = format!(
        "DELETE FROM masterpiece_moves AS d WHERE {over} AND EXISTS (SELECT 1 FROM masterpiece_moves o WHERE
         o.week = d.week AND o.player = d.player AND o.n > d.n)"
    );
    let deleted = db.execute(&opens, [floor])? + db.execute(&moves, [floor])?;
    db.execute(
        &format!("UPDATE masterpiece_boards AS d SET compacted = 1 WHERE compacted = 0 AND {over}"),
        [floor],
    )?;
    Ok(deleted)
}

/// The read of `/v1/masterpiece/weeks/{week}`, `.../ranking` or `.../players/{player}`.
pub fn route(parts: &[&str], query: &str) -> std::result::Result<Option<Read>, BadRequest> {
    let at = |value: u64| i64::try_from(value).unwrap_or(i64::MAX);
    let week = |w: &str| integer(Some(w), "week", 0, U32_MAX).map(|w| w as i64);
    Ok(Some(match parts {
        ["", "v1", "masterpiece", "weeks", w] => {
            let p = parameters(query, &[], &["viewer"])?;
            let (week, viewer) = (week(w)?, p.get("viewer").map(|v| player_id(v)).transpose()?);
            Box::new(move |db, served, names| week_answer(db, at(served.number), week, viewer.as_deref(), names))
        }
        ["", "v1", "masterpiece", "weeks", w, "players", player] => {
            parameters(query, &[], &[])?;
            let (week, player) = (week(w)?, player_id(player)?);
            Box::new(move |db, served, _| board_answer(db, at(served.number), week, &player))
        }
        ["", "v1", "masterpiece", "weeks", w, "ranking"] => {
            let p = parameters(query, &[], &["limit", "offset", "viewer"])?;
            let limit = limit_of(p.get("limit").map(String::as_str))? as usize;
            let offset = p
                .get("offset")
                .map_or(Ok(0), |o| integer(Some(o), "offset", 0, U32_MAX))? as usize;
            let (week, viewer) = (week(w)?, p.get("viewer").map(|v| player_id(v)).transpose()?);
            Box::new(move |db, served, names| {
                ranking(db, at(served.number), week, [limit, offset], viewer.as_deref(), names)
            })
        }
        _ => return Ok(None),
    }))
}

/// A board of a week at `head`: its player, game, last move's state, and its place among the counted (0: not counted).
struct Row {
    player: String,
    game_id: i64,
    moves: i64,
    discards: i64,
    points: i64,
    size: i64,
    score: i64,
    bucket: i64,
    place: i64,
}

/// The week's boards at `head`: the counted ones first, by score (then the one that played its last move first, then the
/// lower player id), each at the claim's place (1 plus the counted boards of the buckets above its own); then the others.
fn boards(db: &Connection, head: i64, week: i64) -> rusqlite::Result<Vec<Row>> {
    let sql = "WITH m AS (SELECT player, n, points, size, discards, score, bucket, block, tx, idx, row_number() OVER
               (PARTITION BY player ORDER BY n DESC) AS r FROM masterpiece_moves WHERE week = ?1 AND block <= ?2)
               SELECT b.player, b.game_id, coalesce(m.n, 0), coalesce(m.discards, 0), coalesce(m.points, 0),
               coalesce(m.size, 0), coalesce(m.score, 0), coalesce(m.bucket, 0)
               FROM masterpiece_boards b LEFT JOIN m ON m.player = b.player AND m.r = 1
               WHERE b.week = ?1 AND b.block <= ?2
               ORDER BY coalesce(m.bucket, 0) != 0 DESC, coalesce(m.score, 0) DESC, coalesce(m.block, b.block),
               coalesce(m.tx, b.tx), coalesce(m.idx, b.idx), b.player";
    let mut statement = db.prepare_cached(sql)?;
    let rows = statement.query_map([week, head], |r| {
        Ok(Row {
            player: r.get(0)?,
            game_id: r.get(1)?,
            moves: r.get(2)?,
            discards: r.get(3)?,
            points: r.get(4)?,
            size: r.get(5)?,
            score: r.get(6)?,
            bucket: r.get(7)?,
            place: 0,
        })
    })?;
    let mut rows = rows.collect::<rusqlite::Result<Vec<_>>>()?;
    // The counted boards come by score, so by bucket: a bucket's first board's place is every board's of it
    let mut place = 0;
    for at in 0..rows.len() {
        if rows[at].bucket == 0 {
            break;
        }
        if at == 0 || rows[at].bucket != rows[at - 1].bucket {
            place = at as i64 + 1;
        }
        rows[at].place = place;
    }
    Ok(rows)
}

/// `player`'s claim of `week` at `head` as JSON.
fn claim(db: &Connection, head: i64, week: i64, player: &str) -> rusqlite::Result<Option<String>> {
    let sql = "SELECT place, counted, tier, cobbles, block FROM masterpiece_claims WHERE week = ?1 AND player = ?2
               AND block <= ?3";
    let row = |r: &rusqlite::Row| {
        let mut obj = Obj::new();
        for (at, name) in ["place", "counted", "tier", "cobbles", "block"].into_iter().enumerate() {
            obj = obj.raw(name, r.get::<_, i64>(at)?);
        }
        Ok(obj.end())
    };
    db.prepare_cached(sql)?
        .query_row(params![week, player, head], row)
        .optional()
}

/// A counted board as an entry of the ranking.
fn entry(db: &Connection, head: i64, row: &Row, names: Option<&Resolver>) -> std::result::Result<String, Failure> {
    let obj = Obj::new()
        .raw("place", row.place)
        .str("player_id", &row.player)
        .raw("name", display_name(db, head, &row.player, names)?);
    Ok(obj
        .raw("size", row.size)
        .raw("points", row.points)
        .raw("score", row.score)
        .end())
}

/// The days opened and the card in hand of `player`'s board of `week` at `head`: its last open, and its last move's hand
/// when that move came after it.
fn opened(db: &Connection, head: i64, week: i64, player: &str, moves: i64) -> rusqlite::Result<(i64, i64)> {
    let sql = "SELECT day, hand, moves FROM masterpiece_opens WHERE week = ?1 AND player = ?2 AND block <= ?3
               ORDER BY day DESC LIMIT 1";
    let open: Option<[i64; 3]> = db
        .prepare_cached(sql)?
        .query_row(params![week, player, head], |r| Ok([r.get(0)?, r.get(1)?, r.get(2)?]))
        .optional()?;
    let sql = "SELECT hand FROM masterpiece_moves WHERE week = ?1 AND player = ?2 AND n = ?3 AND block <= ?4";
    let last: Option<i64> = db
        .prepare_cached(sql)?
        .query_row(params![week, player, moves, head], |r| r.get(0))
        .optional()?;
    Ok(match (open, last) {
        (Some([day, hand, before]), last) if before >= moves || last.is_none() => (day + 1, hand),
        (open, last) => (open.map_or(0, |[day, ..]| day + 1), last.unwrap_or(0)),
    })
}

/// The week: its season and kind, its boards and counted ones, the tiers' bars, the best, the claims, the viewer's board.
fn week_answer(db: &Connection, head: i64, week: i64, viewer: Option<&str>, names: Option<&Resolver>) -> Answer {
    let rows = boards(db, head, week)?;
    let counted: Vec<&Row> = rows.iter().filter(|r| r.bucket != 0).collect();
    let total = counted.len() as i64;
    let bars = last_places(total).map(|(tier, last)| {
        let from = (last > 0).then(|| bound_of(counted[last as usize - 1].bucket - 1));
        Obj::new().raw("tier", tier).raw("place", last).opt("from", from).end()
    });
    let master = match counted.first() {
        Some(row) => Some(entry(db, head, row, names)?),
        None => None,
    };
    let sql = "SELECT count(*) FROM masterpiece_claims WHERE week = ?1 AND block <= ?2";
    let claims: i64 = db.prepare_cached(sql)?.query_row([week, head], |r| r.get(0))?;
    let own = match viewer.and_then(|v| rows.iter().find(|r| r.player == v)) {
        Some(row) => {
            let (days, hand) = opened(db, head, week, &row.player, row.moves)?;
            let (tier, cobbles) = tier_of(row.place, total);
            let obj = Obj::new()
                .str("player_id", &row.player)
                .raw("game_id", row.game_id)
                .raw("opened", days)
                .raw("hand", hand);
            let obj = obj
                .raw("moves", row.moves)
                .raw("discards", row.discards)
                .raw("size", row.size)
                .raw("points", row.points);
            let obj = obj
                .raw("score", row.score)
                .raw("bucket", row.bucket)
                .raw("counted", row.bucket != 0)
                .opt("place", (row.place != 0).then_some(row.place));
            Some(
                obj.raw("tier", tier)
                    .raw("cobbles", cobbles)
                    .opt("claim", claim(db, head, week, &row.player)?)
                    .end(),
            )
        }
        None => None,
    };
    let obj = Obj::new()
        .raw("week", week)
        .raw("season", week % 4)
        .raw("kind", kind_of(week))
        .raw("boards", rows.len())
        .raw("builders", total);
    let obj = obj.raw("bars", list(bars)).opt("master", master).raw("claims", claims);
    Ok(obj.opt("own", own).end())
}

/// `player`'s board of `week` at `head`: the week's days' cards, its opens and moves (once compacted, its last ones), its
/// claim; 404 for no board.
fn board_answer(db: &Connection, head: i64, week: i64, player: &str) -> Answer {
    let sql = "SELECT game_id, compacted FROM masterpiece_boards WHERE week = ?1 AND player = ?2 AND block <= ?3";
    let found: Option<(i64, bool)> = db
        .prepare_cached(sql)?
        .query_row(params![week, player, head], |r| Ok((r.get(0)?, r.get(1)?)))
        .optional()?;
    let Some((game_id, compacted)) = found else {
        return Err(Failure::NotFound("board not found"));
    };
    let sql = "SELECT day, cards, block FROM masterpiece_days WHERE week = ?1 AND block <= ?2 ORDER BY day";
    let mut statement = db.prepare_cached(sql)?;
    let days = statement.query_map(params![week, head], |r| {
        let cards: String = r.get(1)?;
        let codes = list((0..DAILY).map(|c| plan_of(&cards, c).to_string()));
        let obj = Obj::new().raw("day", r.get::<_, i64>(0)?).raw("cards", codes);
        Ok(obj.raw("block", r.get::<_, i64>(2)?).end())
    })?;
    let days = days.collect::<rusqlite::Result<Vec<_>>>()?;
    let sql = "SELECT day, hand, block FROM masterpiece_opens WHERE week = ?1 AND player = ?2 AND block <= ?3
               ORDER BY day";
    let mut statement = db.prepare_cached(sql)?;
    let opens = statement.query_map(params![week, player, head], |r| {
        let obj = Obj::new()
            .raw("day", r.get::<_, i64>(0)?)
            .raw("hand", r.get::<_, i64>(1)?);
        Ok(obj.raw("block", r.get::<_, i64>(2)?).end())
    })?;
    let opens = opens.collect::<rusqlite::Result<Vec<_>>>()?;
    let names = [
        "n",
        "card",
        "plan",
        "orientation",
        "x",
        "y",
        "points",
        "size",
        "discards",
        "score",
        "bucket",
        "hand",
        "block",
    ];
    let sql = format!(
        "SELECT {} FROM masterpiece_moves WHERE week = ?1 AND player = ?2 AND block <= ?3 ORDER BY n",
        names.join(", ")
    );
    let mut statement = db.prepare_cached(&sql)?;
    let moves = statement.query_map(params![week, player, head], |r| {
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
        .raw("compacted", compacted);
    let obj = obj
        .raw("days", list(days))
        .raw("opens", list(opens))
        .raw("moves", list(moves));
    Ok(obj.opt("claim", claim(db, head, week, player)?).end())
}

/// A page of the week's counted boards, their count and the viewer's place (null: not given, or not counted).
fn ranking(
    db: &Connection,
    head: i64,
    week: i64,
    [limit, offset]: [usize; 2],
    viewer: Option<&str>,
    names: Option<&Resolver>,
) -> Answer {
    let rows = boards(db, head, week)?;
    let counted: Vec<&Row> = rows.iter().filter(|r| r.bucket != 0).collect();
    let mut entries = Vec::new();
    for row in counted.iter().skip(offset).take(limit) {
        entries.push(entry(db, head, row, names)?);
    }
    let own = viewer
        .and_then(|v| counted.iter().find(|r| r.player == v))
        .map(|row| Obj::new().raw("place", row.place).raw("score", row.score).end());
    let obj = Obj::new()
        .raw("week", week)
        .raw("kind", kind_of(week))
        .raw("builders", counted.len());
    Ok(obj.raw("entries", list(entries)).opt("own", own).end())
}
