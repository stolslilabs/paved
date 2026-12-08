//! The weekly Joust (#1229, part 3; `joust.md`, "On chain"): Guild's registrations, pairings, games, settlements and
//! claims, read by this indexer only into `joust.sql`. The contract stores each band's draw but no opponent: the indexer
//! pairs the week at `JoustPaired` with the contract's rules (`joust/rules.cairo`: the bands from the highest, each
//! shuffled by the Tournament's shuffle from `Poseidon(word, band)`, the odd pool's last carried down, the last carried
//! a bye), keeps each guild's score as its games end (its ten best members' bests, the 11th best, the members who
//! played), and checks every event against them: a registration's rating and band, an entry's game and guild, a
//! result's best and total, a settlement's opponent, outcome and ratings, a claim's Cobbles. A disagreement is a halt,
//! so its standings are those the contract settles and its winners those whose claims it pays. Routes: a guild's week
//! (both sides and the viewer's games), the ranking by rating, a game's result.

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
use crate::tournament::shuffle;

const BANDS: usize = 32;
const GAMES: i64 = 3;
const TOP: usize = 10;
/// Every guild's first rating (`START_RATING`) and the most a joust moves it (`K`).
pub const START_RATING: i64 = 1_000;
const K: i64 = 32;
/// The outcomes (`rules::WIN` to `BYE`).
pub const WIN: i64 = 1;
pub const LOSS: i64 = 2;
pub const DRAW: i64 = 3;
pub const BYE: i64 = 4;
/// The Cobbles of each member who played: a win's or a bye's, else (`WIN_COBBLES`, `LOSS_COBBLES`).
const COBBLES: [i64; 2] = [50, 15];
/// `rules::threshold` 1 to 32: a win moves a rating by the number of them at or below the opponent's rating less its own.
const THRESHOLDS: [i64; 32] = [
    -719, -523, -428, -364, -314, -273, -237, -205, -176, -149, -124, -100, -77, -54, -32, -10, 11, 33, 55, 78, 101,
    125, 150, 177, 206, 238, 274, 315, 365, 429, 524, 720,
];

/// `rules::band_of`: a rating's hundreds, clamped to the 32 bands.
pub fn band_of(rating: i64) -> i64 {
    (rating.max(0) / 100).min(BANDS as i64 - 1)
}

/// `rules::rating_change`: a win's from the thresholds, a draw's 16 less, a loss's 32 less; a bye's none.
pub fn rating_change(own: i64, theirs: i64, outcome: i64) -> i64 {
    let win = THRESHOLDS.iter().filter(|&&t| t <= theirs - own).count() as i64;
    match outcome {
        BYE => 0,
        WIN => win,
        DRAW => win - K / 2,
        _ => win - K,
    }
}

/// A guild's score (`rules::Score`): its ten best members' bests, the 11th best (0: none), the members who played.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Score {
    pub total: i64,
    pub eleventh: i64,
    pub played: i64,
}

impl Score {
    /// The score of the members' bests, in any order.
    pub fn of(mut bests: Vec<i64>) -> Score {
        bests.sort_unstable_by(|a, b| b.cmp(a));
        let total = bests.iter().take(TOP).sum();
        Score {
            total,
            eleventh: bests.get(TOP).copied().unwrap_or(0),
            played: bests.len() as i64,
        }
    }
}

/// `rules::outcome`: a total of zero loses; else the higher total, the higher 11th, the more members who played win.
pub fn outcome(own: Score, theirs: Score) -> i64 {
    let key = |s: Score| (s.total, s.eleventh, s.played);
    match (own.total, key(own).cmp(&key(theirs))) {
        (0, _) | (_, std::cmp::Ordering::Less) => LOSS,
        (_, std::cmp::Ordering::Greater) => WIN,
        _ => DRAW,
    }
}

/// A guild of a week's pairing: its band and its registration index there.
pub type Entry = (i64, i64);

/// `rules::draw_bands` and `opponent`: each guild (band, registration index) with its opponent's, None for the bye, from
/// the 32 bands' counts (band 0 first) and the week's word.
pub fn pairs(counts: [i64; BANDS], word: Felt) -> Vec<(Entry, Option<Entry>)> {
    let (mut out, mut carried) = (Vec::new(), None);
    for band in (0..BANDS).rev().filter(|&b| counts[b] != 0) {
        let n = counts[band];
        let (a, c) = shuffle(n as u128, Poseidon::hash_array(&[word, Felt::from(band as u64)]));
        let mut slots = vec![0; n as usize];
        for index in 0..n {
            slots[((a * index as u128 + c) % n as u128) as usize] = index;
        }
        let mut pool: Vec<_> = carried.take().into_iter().collect();
        pool.extend(slots.into_iter().map(|index| (band as i64, index)));
        if pool.len() % 2 == 1 {
            carried = pool.pop();
        }
        for pair in pool.chunks(2) {
            out.extend([(pair[0], Some(pair[1])), (pair[1], Some(pair[0]))]);
        }
    }
    out.extend(carried.map(|last| (last, None)));
    out
}

/// The decoder's rules: a guild id, a band of the 32, a game of the 3, a best at least the score, an outcome of the
/// four, a claim of 50 or 15 Cobbles.
pub fn decode(
    event: Indexed,
    key: impl Fn(usize) -> u64,
    datum: impl Fn(usize) -> u64,
) -> std::result::Result<(), String> {
    match event {
        Indexed::JoustRegistered if key(2) == 0 || datum(2) >= BANDS as u64 => {
            Err(format!("guild {}, band {}", key(2), datum(2)))
        }
        Indexed::JoustEntered if datum(0) == 0 || !(1..=GAMES as u64).contains(&datum(2)) => {
            Err(format!("guild {}, game {}", datum(0), datum(2)))
        }
        Indexed::JoustRecorded if datum(0) == 0 || datum(3) < datum(2) => Err(format!(
            "guild {}, best {} under the score {}",
            datum(0),
            datum(3),
            datum(2)
        )),
        Indexed::JoustSettled if key(2) == 0 || !(1..=BYE as u64).contains(&datum(2)) => {
            Err(format!("guild {}, outcome {}", key(2), datum(2)))
        }
        Indexed::JoustClaimed if datum(0) == 0 || !COBBLES.contains(&(datum(1) as i64)) => {
            Err(format!("guild {}, {} cobbles", datum(0), datum(1)))
        }
        _ => Ok(()),
    }
}

/// A player's games of a week at `head`, as one jouster: their guild, number, games, best and when it was reached,
/// their game still open (entered, not recorded).
#[derive(Debug, Clone)]
struct Jouster {
    player: String,
    guild: i64,
    member: i64,
    games: i64,
    best: Option<i64>,
    reached: [i64; 3],
    open: Option<i64>,
}

/// The jousters of `week` at `head`, of one guild or one player: those with a best first, the higher then the earlier
/// reached (the contract's top ten), then the others by number.
fn jousters(
    db: &Connection,
    head: i64,
    week: i64,
    of: std::result::Result<i64, &str>,
) -> rusqlite::Result<Vec<Jouster>> {
    let sql = "SELECT player, guild_id, member, game_id, CASE WHEN recorded_block <= ?1 THEN score END, recorded_block,
               recorded_tx, recorded_idx, coalesce(entered, game) FROM joust_games WHERE week = ?2 AND block <= ?1 AND (guild_id = ?3 OR player = ?4)
               ORDER BY player, game";
    let (guild, player) = match of {
        Ok(guild) => (guild, ""),
        Err(player) => (0, player),
    };
    let mut statement = db.prepare_cached(sql)?;
    let mut rows = statement.query(params![head, week, guild, player])?;
    let mut out: Vec<Jouster> = Vec::new();
    while let Some(r) = rows.next()? {
        let player: String = r.get(0)?;
        let (score, at): (Option<i64>, [i64; 3]) = (
            r.get(4)?,
            [r.get(5).unwrap_or(0), r.get(6).unwrap_or(0), r.get(7).unwrap_or(0)],
        );
        if out.last().is_none_or(|j| j.player != player) {
            let (guild, member) = (r.get(1)?, r.get(2)?);
            out.push(Jouster {
                player,
                guild,
                member,
                games: 0,
                best: None,
                reached: [0; 3],
                open: None,
            });
        }
        let Some(j) = out.last_mut() else { continue };
        // The game's number (or, compacted, the player's games), not a count of rows: a compacted week keeps a player's
        // best game and last open one only
        j.games = j.games.max(r.get(8)?);
        j.open = score.is_none().then_some(r.get(3)?);
        if let Some(score) = score.filter(|&s| j.best.is_none_or(|b| s > b)) {
            (j.best, j.reached) = (Some(score), at);
        }
    }
    out.sort_by_key(|j| (j.best.is_none(), j.best.map(|b| -b), j.reached, j.member));
    Ok(out)
}

/// Compacts the weeks settled at or below `floor` (`Store::prune`: no rewind reaches them) to their final standing: of
/// each settled guild's games, each player's best (the first that reached it) and their last game when it was never
/// recorded (the contract's game still open), each with the player's games counted (`entered`); every other game row
/// is deleted. What stays answers every route as
/// before but `/v1/joust/games/{id}` of a deleted game (404), and is what a later claim is checked against (a finished
/// game for the guild). Kept: every past week, at most two game rows per player (one per player who finished a game but
/// for an open game left at the week's end), beside the guild's registration, pair and settlement and the claims.
pub fn prune(db: &Connection, floor: i64) -> rusqlite::Result<usize> {
    let settled = "EXISTS (SELECT 1 FROM joust_settlements s WHERE s.week = g.week AND s.guild_id = g.guild_id
                   AND s.block <= ?1)";
    let sql = format!(
        "UPDATE joust_games AS g SET entered = (SELECT max(game) FROM joust_games o WHERE o.week = g.week
         AND o.player = g.player) WHERE entered IS NULL AND {settled}"
    );
    db.execute(&sql, [floor])?;
    let sql = format!(
        "DELETE FROM joust_games AS g WHERE {settled} AND CASE WHEN g.recorded_block IS NULL
         THEN EXISTS (SELECT 1 FROM joust_games o WHERE o.week = g.week AND o.player = g.player AND o.game > g.game)
         ELSE EXISTS (SELECT 1 FROM joust_games o WHERE o.week = g.week AND o.player = g.player
         AND o.recorded_block IS NOT NULL AND (o.score > g.score OR (o.score = g.score
         AND (o.recorded_block, o.recorded_tx, o.recorded_idx) < (g.recorded_block, g.recorded_tx, g.recorded_idx))))
         END"
    );
    db.execute(&sql, [floor])
}

/// A guild's score of `week` at `head`.
fn score(db: &Connection, head: i64, week: i64, guild: i64) -> rusqlite::Result<Score> {
    Ok(Score::of(
        jousters(db, head, week, Ok(guild))?
            .iter()
            .filter_map(|j| j.best)
            .collect(),
    ))
}

/// A guild's rating at `head`: its last settlement's, 1,000 before its first.
fn rating(db: &Connection, head: i64, guild: i64) -> rusqlite::Result<i64> {
    let sql = "SELECT after FROM joust_settlements WHERE guild_id = ?1 AND block <= ?2 ORDER BY week DESC LIMIT 1";
    let found = db
        .prepare_cached(sql)?
        .query_row([guild, head], |r| r.get(0))
        .optional()?;
    Ok(found.unwrap_or(START_RATING))
}

fn one(db: &Connection, sql: &str, values: impl rusqlite::Params) -> rusqlite::Result<Option<i64>> {
    db.prepare_cached(sql)?.query_row(values, |r| r.get(0)).optional()
}

/// Applies a Joust event (`apply::event`) at its position (block, transaction, event): each one checked against the
/// contract's rules.
pub(crate) fn apply(tx: &Transaction<'_>, f: &Fields, event: Indexed, [at, t, i]: [i64; 3]) -> Result<()> {
    let (week, player, guild) = (f.int("week"), f.padded("player"), f.int("guild_id"));
    let halt = |why: String| {
        Err(Error::Halt(format!(
            "{} in block {at}: week {week}, {why}",
            event.name()
        )))
    };
    let paired = one(tx, "SELECT 1 FROM joust_pairings WHERE week = ?1", [week])?.is_some();
    match event {
        Indexed::JoustRegistered => {
            let (band, index, given) = (f.int("band"), f.int("index"), f.signed("rating"));
            let next = one(
                tx,
                "SELECT count(*) FROM joust_teams WHERE week = ?1 AND band = ?2",
                [week, band],
            )?;
            let ours = rating(tx, at, guild)?;
            let sql =
                "INSERT INTO joust_teams (block, week, guild_id, band, idx, rating) VALUES (?1, ?2, ?3, ?4, ?5, ?6)";
            if paired
                || (given, band, Some(index)) != (ours, band_of(ours), next)
                || tx.execute(sql, params![at, week, guild, band, index, given]).is_err()
            {
                return halt(format!(
                    "guild {guild}: rating {given} in band {band} at {index}; the indexer has {ours} at {next:?}, or \
                     registered or paired already"
                ));
            }
        }
        Indexed::JoustPaired => {
            let sql = "INSERT INTO joust_pairings (block, week, word) VALUES (?1, ?2, ?3)";
            if paired || tx.execute(sql, params![at, week, f.padded("word")]).is_err() {
                return halt("paired already".into());
            }
            let mut counts = [0; BANDS];
            let sql = "SELECT band, count(*) FROM joust_teams WHERE week = ?1 GROUP BY band";
            for row in tx
                .prepare(sql)?
                .query_map([week], |r| Ok((r.get::<_, i64>(0)?, r.get(1)?)))?
            {
                let (band, count) = row?;
                counts[(band as usize).min(BANDS - 1)] = count;
            }
            let guild_at = |(band, index): (i64, i64)| {
                one(
                    tx,
                    "SELECT guild_id FROM joust_teams WHERE week = ?1 AND band = ?2 AND idx = ?3",
                    [week, band, index],
                )
            };
            let sql = "INSERT INTO joust_pairs (block, week, guild_id, opponent) VALUES (?1, ?2, ?3, ?4)";
            for (own, theirs) in pairs(counts, Felt::from_hex(&f.padded("word")).unwrap_or_default()) {
                let theirs = theirs.map(guild_at).transpose()?.flatten().unwrap_or(0);
                tx.execute(sql, params![at, week, guild_at(own)?.unwrap_or(0), theirs])?;
            }
        }
        Indexed::JoustEntered => {
            let game = f.int("game");
            let earlier = jousters(tx, at, week, Err(player.as_str()))?.pop();
            let registered = one(
                tx,
                "SELECT 1 FROM joust_teams WHERE week = ?1 AND guild_id = ?2",
                [week, guild],
            )?;
            let next = match &earlier {
                Some(j) => (j.guild == guild && j.open.is_none()).then_some((j.games + 1, j.member)),
                None => {
                    let sql = "SELECT count(DISTINCT player) FROM joust_games WHERE week = ?1 AND guild_id = ?2";
                    Some((1, one(tx, sql, [week, guild])?.unwrap_or(0) + 1))
                }
            };
            let sql = "INSERT INTO joust_games (block, week, player, game, guild_id, member, game_id)
                       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)";
            let Some((expected, member)) = next.filter(|n| paired && registered.is_some() && n.0 == game) else {
                return halt(format!(
                    "{player}'s game {game} for guild {guild}: not paired, not registered, another guild's player, a \
                     game open, or not their next"
                ));
            };
            if tx
                .execute(
                    sql,
                    params![at, week, player, expected, guild, member, f.int("game_id")],
                )
                .is_err()
            {
                return halt(format!("game {} entered already", f.int("game_id")));
            }
        }
        Indexed::JoustRecorded => {
            let (id, given) = (f.int("game_id"), [f.int("score"), f.int("best"), f.int("total")]);
            let before = jousters(tx, at, week, Err(player.as_str()))?.pop();
            let total_before = score(tx, at, week, guild)?.total;
            let sql = "UPDATE joust_games SET score = ?1, best_before = ?2, total_before = ?3, total = ?4, recorded_block = ?5,
                       recorded_tx = ?6, recorded_idx = ?7 WHERE week = ?8 AND player = ?9 AND game_id = ?10 AND guild_id = ?11
                       AND recorded_block IS NULL";
            let best = before.as_ref().and_then(|j| j.best);
            let row = params![
                given[0],
                best,
                total_before,
                given[2],
                at,
                t,
                i,
                week,
                player,
                id,
                guild
            ];
            if tx.execute(sql, row)? != 1 {
                return halt(format!(
                    "{player}'s game {id} for guild {guild}: not entered, or recorded already"
                ));
            }
            let ours = [
                given[0],
                best.map_or(given[0], |b| b.max(given[0])),
                score(tx, at, week, guild)?.total,
            ];
            if ours != given {
                return halt(format!(
                    "game {id}: score, best and total {given:?}; the indexer has {ours:?}"
                ));
            }
        }
        Indexed::JoustSettled => {
            let (theirs, given) = (
                f.int("opponent"),
                [f.int("total"), f.int("outcome"), f.signed("before"), f.signed("after")],
            );
            let pair = one(
                tx,
                "SELECT opponent FROM joust_pairs WHERE week = ?1 AND guild_id = ?2",
                [week, guild],
            )?;
            let own = score(tx, at, week, guild)?;
            let before = rating(tx, at, guild)?;
            let (result, after) = if theirs == 0 {
                (BYE, before)
            } else {
                let sql = "SELECT before FROM joust_settlements WHERE week = ?1 AND guild_id = ?2";
                let their_before = match one(tx, sql, [week, theirs])? {
                    Some(b) => b,
                    None => rating(tx, at, theirs)?,
                };
                let result = outcome(own, score(tx, at, week, theirs)?);
                (result, before + rating_change(before, their_before, result))
            };
            let ours = [own.total, result, before, after];
            let sql = "INSERT INTO joust_settlements (block, week, guild_id, opponent, total, outcome, before, after)
                       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)";
            if pair != Some(theirs)
                || ours != given
                || tx
                    .execute(sql, params![at, week, guild, theirs, own.total, result, before, after])
                    .is_err()
            {
                return halt(format!(
                    "guild {guild} against {theirs}: total, outcome and ratings {given:?}; the pairing gives {pair:?} and \
                     {ours:?}, or settled already"
                ));
            }
        }
        _ => {
            let given = f.int("cobbles");
            let played = jousters(tx, at, week, Err(player.as_str()))?
                .pop()
                .filter(|j| j.guild == guild && j.best.is_some());
            let sql = "SELECT outcome FROM joust_settlements WHERE week = ?1 AND guild_id = ?2";
            let result = one(tx, sql, [week, guild])?;
            let ours = result.map(|o| COBBLES[usize::from(o != WIN && o != BYE)]);
            let sql = "INSERT INTO joust_claims (block, week, player, guild_id, cobbles) VALUES (?1, ?2, ?3, ?4, ?5)";
            if played.is_none()
                || ours != Some(given)
                || tx.execute(sql, params![at, week, player, guild, given]).is_err()
            {
                return halt(format!(
                    "{player} for guild {guild}: {given} cobbles, the settlement gives {ours:?}; no game played, or \
                     claimed already"
                ));
            }
        }
    }
    Ok(())
}

type Answer = std::result::Result<String, Failure>;

/// The read of `/v1/joust/weeks/{week}/guilds/{guild}?viewer`, `/v1/joust/ranking?limit&offset&guild` or
/// `/v1/joust/games/{id}`.
pub fn route(parts: &[&str], query: &str) -> std::result::Result<Option<Read>, BadRequest> {
    let at = |value: u64| i64::try_from(value).unwrap_or(i64::MAX);
    let id = |value: &str, name: &str| integer(Some(value), name, 1, U32_MAX).map(|n| n as i64);
    Ok(Some(match parts {
        ["", "v1", "joust", "weeks", w, "guilds", g] => {
            let p = parameters(query, &[], &["viewer"])?;
            let week = integer(Some(w), "week", 0, U32_MAX)? as i64;
            let (guild, viewer) = (id(g, "guild_id")?, p.get("viewer").map(|v| player_id(v)).transpose()?);
            Box::new(move |db, served, names| {
                week_answer(db, at(served.number), [week, guild], viewer.as_deref(), names)
            })
        }
        ["", "v1", "joust", "ranking"] => {
            let p = parameters(query, &[], &["limit", "offset", "guild"])?;
            let limit = limit_of(p.get("limit").map(String::as_str))? as usize;
            let offset = p
                .get("offset")
                .map_or(Ok(0), |o| integer(Some(o), "offset", 0, U32_MAX))? as usize;
            let own = p.get("guild").map(|g| id(g, "guild")).transpose()?;
            Box::new(move |db, served, _| ranking(db, at(served.number), limit, offset, own))
        }
        ["", "v1", "joust", "games", g] => {
            parameters(query, &[], &[])?;
            let game = id(g, "game_id")?;
            Box::new(move |db, served, _| game_answer(db, at(served.number), game))
        }
        _ => return Ok(None),
    }))
}

/// A guild's name and emblem at `head` as JSON values (null: not created then).
fn shown(db: &Connection, head: i64, guild: i64, obj: Obj) -> rusqlite::Result<Obj> {
    let sql = "SELECT name, (SELECT emblem FROM guild_settings s WHERE s.guild_id = g.guild_id AND s.block <= ?2
               ORDER BY s.block DESC, s.tx DESC, s.idx DESC LIMIT 1) FROM guilds g WHERE guild_id = ?1 AND created_block <= ?2";
    let found: Option<(String, Option<i64>)> = db
        .prepare_cached(sql)?
        .query_row([guild, head], |r| Ok((r.get(0)?, r.get(1)?)))
        .optional()?;
    let (name, emblem) = found.map_or((None, None), |(n, e)| (Some(n), e));
    Ok(obj
        .raw("guild_id", guild)
        .opt_str("name", name.as_deref())
        .opt("emblem", emblem))
}

/// A guild's side of `week` at `head`; None when it did not register.
fn side(
    db: &Connection,
    head: i64,
    [week, guild]: [i64; 2],
    names: Option<&Resolver>,
) -> std::result::Result<Option<String>, Failure> {
    let sql = "SELECT band, idx, rating FROM joust_teams WHERE week = ?1 AND guild_id = ?2 AND block <= ?3";
    let row = |r: &rusqlite::Row| Ok([r.get::<_, i64>(0)?, r.get(1)?, r.get(2)?]);
    let Some([band, index, rating]) = db.prepare_cached(sql)?.query_row([week, guild, head], row).optional()? else {
        return Ok(None);
    };
    let all = jousters(db, head, week, Ok(guild))?;
    let score = Score::of(all.iter().filter_map(|j| j.best).collect());
    let mut top = Vec::new();
    for j in all.iter().filter(|j| j.best.is_some()).take(TOP) {
        let obj = Obj::new()
            .str("player_id", &j.player)
            .raw("name", display_name(db, head, &j.player, names)?);
        top.push(
            obj.raw("member", j.member)
                .opt("best", j.best)
                .raw("games", j.games)
                .end(),
        );
    }
    let sql =
        "SELECT outcome, before, after, block FROM joust_settlements WHERE week = ?1 AND guild_id = ?2 AND block <= ?3";
    let settled = |r: &rusqlite::Row| {
        let obj = Obj::new()
            .raw("outcome", r.get::<_, i64>(0)?)
            .raw("before", r.get::<_, i64>(1)?);
        Ok(obj
            .raw("after", r.get::<_, i64>(2)?)
            .raw("block", r.get::<_, i64>(3)?)
            .end())
    };
    let settlement = db
        .prepare_cached(sql)?
        .query_row([week, guild, head], settled)
        .optional()?;
    let obj = shown(db, head, guild, Obj::new())?
        .raw("band", band)
        .raw("index", index)
        .raw("rating", rating);
    let obj = obj
        .raw("total", score.total)
        .raw("eleventh", score.eleventh)
        .raw("played", score.played);
    let obj = obj
        .raw("games", all.iter().map(|j| j.games).sum::<i64>())
        .raw("top", list(top));
    Ok(Some(obj.opt("settlement", settlement).end()))
}

/// A guild's week: whether it is paired and how many guilds registered, the guild's side and its opponent's (null: not
/// registered, not paired, or a bye), the viewer's games of the week (null: none).
fn week_answer(
    db: &Connection,
    head: i64,
    [week, guild]: [i64; 2],
    viewer: Option<&str>,
    names: Option<&Resolver>,
) -> Answer {
    let paired = one(
        db,
        "SELECT 1 FROM joust_pairings WHERE week = ?1 AND block <= ?2",
        [week, head],
    )?
    .is_some();
    let guilds = one(
        db,
        "SELECT count(*) FROM joust_teams WHERE week = ?1 AND block <= ?2",
        [week, head],
    )?
    .unwrap_or(0);
    let sql = "SELECT opponent FROM joust_pairs WHERE week = ?1 AND guild_id = ?2 AND block <= ?3";
    let opponent = one(db, sql, [week, guild, head])?;
    let theirs = match opponent.filter(|&o| o != 0) {
        Some(o) => side(db, head, [week, o], names)?,
        None => None,
    };
    let me = match viewer {
        Some(viewer) => me(db, head, week, viewer)?,
        None => None,
    };
    let obj = Obj::new().raw("week", week).raw("paired", paired).raw("guilds", guilds);
    let obj = obj
        .opt("side", side(db, head, [week, guild], names)?)
        .opt("opponent", theirs);
    Ok(obj.raw("bye", opponent == Some(0)).opt("me", me).end())
}

/// The viewer's games of `week`: their guild, number, games, best and its place among their guild's jousters, their
/// game still open, their claim.
fn me(db: &Connection, head: i64, week: i64, viewer: &str) -> std::result::Result<Option<String>, Failure> {
    let Some(j) = jousters(db, head, week, Err(viewer))?.pop() else {
        return Ok(None);
    };
    let place = match j.best {
        Some(_) => jousters(db, head, week, Ok(j.guild))?
            .iter()
            .position(|o| o.player == j.player)
            .map(|p| p + 1),
        None => None,
    };
    let sql = "SELECT cobbles, block FROM joust_claims WHERE week = ?1 AND player = ?2 AND block <= ?3";
    let claim = db.prepare_cached(sql)?.query_row(params![week, viewer, head], |r| {
        Ok(Obj::new()
            .raw("cobbles", r.get::<_, i64>(0)?)
            .raw("block", r.get::<_, i64>(1)?)
            .end())
    });
    let obj = Obj::new()
        .str("player_id", viewer)
        .raw("guild_id", j.guild)
        .raw("member", j.member);
    let obj = obj
        .raw("games", j.games)
        .opt("best", j.best)
        .opt("place", place)
        .opt("open_game", j.open);
    Ok(Some(obj.opt("claim", claim.optional()?).end()))
}

/// The guilds that jousted, by rating (the higher, then the lower id first), a page and the guild `own`'s place; each
/// with its last settlement's move when it settled in the last week settled; the weeks settled.
fn ranking(db: &Connection, head: i64, limit: usize, offset: usize, own: Option<i64>) -> Answer {
    let sql = "WITH s AS (SELECT * FROM joust_settlements WHERE block <= ?1),
               g AS (SELECT guild_id, max(week) AS week, max(max(after), ?2) AS peak FROM s GROUP BY guild_id)
               SELECT g.guild_id, s.after, CASE WHEN g.week = (SELECT max(week) FROM s) THEN s.after - s.before END, g.peak
               FROM g JOIN s ON s.guild_id = g.guild_id AND s.week = g.week ORDER BY s.after DESC, g.guild_id";
    let mut statement = db.prepare_cached(sql)?;
    let rows = statement.query_map([head, START_RATING], |r| {
        Ok((
            r.get::<_, i64>(0)?,
            r.get::<_, i64>(1)?,
            r.get::<_, Option<i64>>(2)?,
            r.get::<_, i64>(3)?,
        ))
    })?;
    let (mut entries, mut place, mut guilds) = (Vec::new(), None, 0);
    for row in rows {
        let (guild, rating, change, peak) = row?;
        guilds += 1;
        if own == Some(guild) {
            place = Some(
                Obj::new()
                    .raw("place", guilds)
                    .raw("rating", rating)
                    .raw("peak", peak)
                    .end(),
            );
        }
        if guilds > offset && entries.len() < limit {
            let obj = shown(db, head, guild, Obj::new().raw("place", guilds))?;
            entries.push(obj.raw("rating", rating).opt("change", change).end());
        }
    }
    let sql = "SELECT count(DISTINCT week) FROM joust_settlements WHERE block <= ?1";
    let jousts = one(db, sql, [head])?.unwrap_or(0);
    let obj = Obj::new()
        .raw("jousts", jousts)
        .raw("guilds", guilds)
        .raw("entries", list(entries));
    Ok(obj.opt("own", place).end())
}

/// A Joust game at `head`: its week, player, guild and number, and once recorded its score, the player's best and the
/// guild's total before and after it; 404 for no Joust game.
fn game_answer(db: &Connection, head: i64, game: i64) -> Answer {
    let sql = "SELECT week, player, guild_id, game, recorded_block <= ?2, score, best_before, total_before, total
               FROM joust_games WHERE game_id = ?1 AND block <= ?2";
    let row = |r: &rusqlite::Row| {
        let obj = Obj::new()
            .raw("game_id", game)
            .raw("week", r.get::<_, i64>(0)?)
            .str("player_id", &r.get::<_, String>(1)?);
        let obj = obj
            .raw("guild_id", r.get::<_, i64>(2)?)
            .raw("game", r.get::<_, i64>(3)?);
        let recorded = r.get::<_, Option<bool>>(4)? == Some(true);
        let field =
            |at: usize| -> rusqlite::Result<Option<i64>> { Ok(r.get::<_, Option<i64>>(at)?.filter(|_| recorded)) };
        let (score, best) = (field(5)?, field(6)?);
        let after = score.map(|s| best.map_or(s, |b| b.max(s)));
        let obj = obj
            .raw("recorded", recorded)
            .opt("score", score)
            .opt("best_before", best)
            .opt("best_after", after);
        Ok(obj.opt("total_before", field(7)?).opt("total_after", field(8)?).end())
    };
    let found = db.prepare_cached(sql)?.query_row([game, head], row).optional()?;
    found.ok_or(Failure::NotFound("game not found"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_rating_table_and_the_outcomes_are_the_contracts() {
        assert_eq!(rating_change(1_000, 1_000, WIN), 16);
        assert_eq!(rating_change(1_000, 1_000, LOSS), -16);
        assert_eq!(rating_change(1_000, 1_000, DRAW), 0);
        assert_eq!(rating_change(1_000, 1_200, WIN), 24);
        assert_eq!(rating_change(1_184, 1_196, WIN), 17);
        assert_eq!(rating_change(1_000, 1_400, BYE), 0);
        assert_eq!(
            (
                rating_change(0, -720, WIN),
                rating_change(0, -719, WIN),
                rating_change(0, 720, WIN)
            ),
            (0, 1, 32)
        );
        assert_eq!(
            [
                band_of(-50),
                band_of(999),
                band_of(1_000),
                band_of(3_100),
                band_of(9_999)
            ],
            [0, 9, 10, 31, 31]
        );
        let s = |total, eleventh, played| Score {
            total,
            eleventh,
            played,
        };
        assert_eq!(outcome(s(10, 5, 11), s(10, 4, 11)), WIN);
        assert_eq!(outcome(s(10, 5, 11), s(10, 5, 12)), LOSS);
        assert_eq!(outcome(s(10, 0, 10), s(10, 0, 10)), DRAW);
        assert_eq!(outcome(s(0, 0, 3), s(0, 0, 0)), LOSS);
        assert_eq!(Score::of((1..=12).map(|k| 10 * k).collect()), s(750, 20, 12));
    }
}
