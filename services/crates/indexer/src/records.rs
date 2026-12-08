//! A player's records (#1228, part 5b): the profile's Stats and Hall of Fame (`packages/app/src/data/player-records.ts`).
//!
//! The Stats are `records.sql`'s rows, one per structure a Challenge game closes (`Scored`), for the game's player, in
//! the season of its block: by season and in all, the points scored, the best closing's points and the structures closed,
//! then the same per structure type (City, Road, Forest, Wonder). A structure scored on a tie (`Scored` of player 0, no
//! points, D-19) still counts as closed, as the game's own counters count it.
//!
//! The Hall of Fame is `crowns.sql`'s rows: for each season from 1 to the served one, the crowns `Matchmaker.league` gave
//! at its last second (the served time for the season under way) and their league; none for a season that ended before
//! the player's first count.
//!
//! The seasons are the clock's at the served block (`season_clocks`), read as of it. Route: `/v1/players/{id}/records`.

use std::collections::BTreeMap;

use rusqlite::{Connection, OptionalExtension, Transaction, params};

use crate::api::{BadRequest, Failure, Read, parameters};
use crate::fields::Fields;
use crate::json::{Obj, list};
use crate::players::player_id;
use crate::seasons::{crowns_at, league_of, season_of, season_start};
use crate::store::{Error, Result};

/// The structure types that score (`types/category.cairo`'s `u8`), in the Stats' order. Roads' stops (4) and none (0)
/// never close.
pub const CATEGORIES: [(i64, &str); 4] = [(3, "City"), (2, "Road"), (1, "Forest"), (5, "Wonder")];

/// The decoder's rules: a structure type that scores, no points to nobody (a tie's player is 0).
pub fn decode(datum: impl Fn(usize) -> u64) -> std::result::Result<(), String> {
    let (category, points) = (datum(1), datum(3));
    if !CATEGORIES.iter().any(|(c, _)| u64::try_from(*c) == Ok(category)) {
        return Err(format!("category {category}, not a structure that scores"));
    }
    if datum(0) == 0 && points != 0 {
        return Err(format!("{points} points to player 0"));
    }
    Ok(())
}

/// Applies a `Scored` at `[block, tx, idx, time]`: a structure of a Challenge game under way, won by its player or by
/// nobody, in the season the Matchmaker's clock gives the block's time.
pub(crate) fn apply(tx: &Transaction<'_>, f: &Fields, [at, t, i, time]: [i64; 4]) -> Result<()> {
    let game = f.int("game_id");
    let sql = "SELECT player_id FROM games WHERE contract = 'challenge' AND game_id = ?1 AND over = 0";
    let player: Option<String> = tx.prepare_cached(sql)?.query_row([game], |r| r.get(0)).optional()?;
    let Some(player) = player.filter(|p| f.is_zero("player_id") || *p == f.padded("player_id")) else {
        return Err(Error::Halt(format!(
            "Scored of challenge game {game} in block {at} (transaction {t}, event {i}): no such game under way, or \
             won by another player than its own"
        )));
    };
    let season = i64::try_from(season_of(unsigned(clock(tx, at)?), unsigned(time))).unwrap_or(i64::MAX);
    let sql = "INSERT INTO scores (block, tx, idx, game_id, player_id, season, category, size, points)
               VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)";
    let row = params![
        at,
        t,
        i,
        game,
        player,
        season,
        f.int("category"),
        f.int("size"),
        f.int("points")
    ];
    tx.prepare_cached(sql)?.execute(row)?;
    Ok(())
}

fn unsigned(n: i64) -> u64 {
    u64::try_from(n).unwrap_or_default()
}

/// The clock's season 1 at block `head` (0: none set).
fn clock(db: &Connection, head: i64) -> rusqlite::Result<i64> {
    let sql = "SELECT start FROM season_clocks WHERE block <= ?1 ORDER BY block DESC, tx DESC, idx DESC LIMIT 1";
    Ok(db
        .prepare_cached(sql)?
        .query_row([head], |r| r.get(0))
        .optional()?
        .unwrap_or(0))
}

/// The read of `/v1/players/{id}/records`; None for another path.
pub fn route(parts: &[&str], query: &str) -> std::result::Result<Option<Read>, BadRequest> {
    let ["", "v1", "players", player, "records"] = parts else {
        return Ok(None);
    };
    parameters(query, &[], &[])?;
    let player = player_id(player)?;
    Ok(Some(Box::new(move |db, served, _| {
        let head = i64::try_from(served.number).unwrap_or(i64::MAX);
        records(db, head, served.timestamp, &player)
    })))
}

/// A span's figures: the points, the best closing's, the structures closed.
#[derive(Clone, Copy, Default)]
struct Figures {
    points: i64,
    best: i64,
    closed: i64,
}

impl Figures {
    fn add(&mut self, other: Figures) {
        self.points += other.points;
        self.best = self.best.max(other.best);
        self.closed += other.closed;
    }

    fn json(self, obj: Obj) -> Obj {
        obj.raw("points", self.points)
            .raw("best", self.best)
            .raw("closed", self.closed)
    }
}

/// A span (a season, or all time) after `obj`'s fields: its figures in all, then per structure type in the Stats' order.
fn span(obj: Obj, types: &BTreeMap<i64, Figures>) -> String {
    let mut whole = Figures::default();
    let structures = CATEGORIES.map(|(category, name)| {
        let figures = types.get(&category).copied().unwrap_or_default();
        whole.add(figures);
        figures.json(Obj::new().str("category", name)).end()
    });
    whole.json(obj).raw("structures", list(structures)).end()
}

/// The player's records at block `head`, at time `now`.
fn records(db: &Connection, head: i64, now: u64, player: &str) -> std::result::Result<String, Failure> {
    let start = unsigned(clock(db, head)?);
    let sql = "SELECT season, category, sum(points), max(points), count(*) FROM scores
               WHERE player_id = ?1 AND block <= ?2 GROUP BY season, category";
    let mut seasons: BTreeMap<i64, BTreeMap<i64, Figures>> = BTreeMap::new();
    let mut all: BTreeMap<i64, Figures> = BTreeMap::new();
    let mut statement = db.prepare_cached(sql)?;
    let mut rows = statement.query(params![player, head])?;
    while let Some(r) = rows.next()? {
        let (season, category) = (r.get(0)?, r.get(1)?);
        let figures = Figures {
            points: r.get(2)?,
            best: r.get(3)?,
            closed: r.get(4)?,
        };
        seasons.entry(season).or_default().insert(category, figures);
        all.entry(category).or_default().add(figures);
    }
    let seasons = seasons
        .iter()
        .map(|(season, types)| span(Obj::new().raw("season", season), types));
    let obj = Obj::new().str("player_id", player).raw("season", season_of(start, now));
    let obj = obj
        .raw("seasons", list(seasons))
        .raw("all_time", span(Obj::new(), &all));
    Ok(obj
        .raw("hall_of_fame", hall_of_fame(db, head, start, now, player)?)
        .end())
}

/// Each season's standing from 1 to the one at `now`, on the clock `start`: the crowns at its last second (at `now` for
/// the one under way) from the player's last count by then, and their league.
fn hall_of_fame(db: &Connection, head: i64, start: u64, now: u64, player: &str) -> rusqlite::Result<String> {
    let sql = "SELECT time, crowns, held, rolled_time FROM crowns WHERE player_id = ?1 AND block <= ?2
               ORDER BY block, tx, idx";
    let mut statement = db.prepare_cached(sql)?;
    let rows = statement.query_map(params![player, head], |r| {
        Ok((
            r.get::<_, i64>(0)?,
            r.get::<_, i64>(1)?,
            r.get::<_, i64>(2)?,
            r.get::<_, i64>(3)?,
        ))
    })?;
    let rows = rows.collect::<rusqlite::Result<Vec<_>>>()?;
    let (mut standings, mut rows, mut last) = (Vec::new(), rows.into_iter().peekable(), None);
    let current = u32::try_from(season_of(start, now)).unwrap_or(u32::MAX);
    for season in 1..=current {
        let end = if season == current {
            now
        } else {
            season_start(start, season + 1) - 1
        };
        while let Some(row) = rows.next_if(|row| unsigned(row.0) <= end) {
            last = Some(row);
        }
        let Some((_, count, held, rolled)) = last else {
            continue;
        };
        let crowns = crowns_at(count, held, unsigned(rolled), start, end);
        let obj = Obj::new().raw("season", season).raw("league", league_of(crowns));
        standings.push(obj.raw("crowns", crowns).end());
    }
    Ok(list(standings))
}
