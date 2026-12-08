//! The weekly Tournament (#1229, part 2; `tournament.md`, "On chain"): its registrations, draws, games and claims, read
//! by this indexer only into `tournament.sql`. The contract stores no bracket; the indexer draws it at `TournamentDrawn`
//! with the contract's rules (`tournament/rules.cairo`: the groups' carry, the shuffle from `Poseidon(word, block)`, the
//! seats), then checks each entry's seat and previous match and each claim's round reached against it: its brackets are
//! those the contract plays, and its winners those the contract's claims accept, or it halts. Routes: a week with the
//! viewer's run, a bracket.

use paved_chain::events::Indexed;
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use starknet_types_core::felt::Felt;
use starknet_types_core::hash::{Poseidon, StarkHash};

use crate::api::{BadRequest, Failure, Read, integer, parameters};
use crate::fields::Fields;
use crate::json::{Obj, list};
use crate::names::Resolver;
use crate::players::{U32_MAX, display_name, player_id};
use crate::store::{Error, Result};

const GROUPS: usize = 9;
const ROUNDS: i64 = 6;
const MIN_GROUP: i64 = 16;
/// The Cobbles of the last round reached (`round_cobbles`), the champion's.
const COBBLES: [i64; 7] = [0, 5, 10, 20, 40, 80, 150];
const CHAMPION: i64 = 300;

/// `rules::groups`: each group's block, its lowest group (a group under 16 with what it carries joins the one below).
pub fn groups(counts: [i64; GROUPS]) -> [usize; GROUPS] {
    let (mut into, mut carried, mut open) = ([0; GROUPS], 0, Vec::new());
    for i in (0..GROUPS).rev() {
        open.push(i);
        if i == 0 || counts[i] + carried >= MIN_GROUP {
            open.drain(..).for_each(|g| into[g] = i);
            carried = 0;
        } else {
            carried += counts[i];
        }
    }
    into
}

/// `rules::shuffle`: the affine map `(a, c)` of a block of `n` players from its seed's low 128 bits.
pub fn shuffle(n: u128, seed: Felt) -> (u128, u128) {
    let low = u128::from_be_bytes(seed.to_bytes_be()[16..].try_into().unwrap_or_default());
    let gcd = |mut a: u128, mut b: u128| {
        while b != 0 {
            (a, b) = (b, a % b);
        }
        a
    };
    if n <= 1 {
        return (0, 0);
    }
    let first = 1 + (low & u128::from(u64::MAX)) % (n - 1);
    let a = (first..first + 64).find(|&a| gcd(a, n) == 1).map_or(1, |a| a % n);
    (a, (low >> 64) % n)
}

/// `rules::place` of position `k` among `n`: the bracket, the seat (the turn's six bits reversed), the bracket's size,
/// the block's brackets.
pub fn place(k: i64, n: i64) -> [i64; 4] {
    let brackets = ((n + 63) / 64).max(1);
    let bracket = k % brackets;
    let seat = ((k / brackets) as u8).reverse_bits() >> 2;
    [
        bracket,
        i64::from(seat),
        (n - bracket + brackets - 1) / brackets,
        brackets,
    ]
}

/// `rules::plays`: the other half of `seat`'s match in `round` holds a seat below the bracket's size.
pub fn plays(seat: i64, size: i64, round: i64) -> bool {
    let other = ((seat >> (round - 1)) ^ 1) as u8;
    i64::from(other.reverse_bits() >> (round + 1)) < size
}

/// A game's result as `rules::beats` counts it: `(score, time)`, an unrecorded one `(0, MAX)`; None: not entered.
type Played = Option<(i64, i64)>;

fn beats(mine: Played, theirs: Played, even: bool) -> bool {
    match (mine, theirs) {
        (None, _) => false,
        (_, None) => true,
        (Some((s, t)), Some((u, v))) => s > u || (s == u && (t < v || (t == v && even))),
    }
}

type Row = (String, i64, Option<i64>, Option<i64>);
type Answer = std::result::Result<String, Failure>;

/// The game of a side of a round (week, into, bracket, round, side) at `head`: its player, id, score and time.
fn row(db: &Connection, head: i64, [week, into, bracket, round, side]: [i64; 5]) -> rusqlite::Result<Option<Row>> {
    let sql = "SELECT player, game_id, CASE WHEN recorded_block <= ?1 THEN score END, CASE WHEN recorded_block <= ?1 THEN
               time END FROM tournament_games WHERE week = ?2 AND into_grp = ?3 AND bracket = ?4 AND round = ?5 AND side = ?6
               AND block <= ?1";
    let row = |r: &rusqlite::Row| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?));
    db.prepare_cached(sql)?
        .query_row(params![head, week, into, bracket, round, side], row)
        .optional()
}

/// A game's result as `beats` counts it.
fn played(row: &Option<Row>) -> Played {
    row.as_ref()
        .map(|(_, _, score, time)| time.map_or((0, i64::MAX), |t| (score.unwrap_or(0), t)))
}

/// The game of a side of a round at `head` as JSON, and its result as `beats` counts it.
fn game(
    db: &Connection,
    head: i64,
    key: [i64; 5],
    names: Option<&Resolver>,
) -> std::result::Result<(Option<String>, Played), Failure> {
    let found = row(db, head, key)?;
    let result = played(&found);
    let Some((player, id, score, time)) = found else {
        return Ok((None, None));
    };
    let obj = Obj::new()
        .raw("round", key[3])
        .raw("side", key[4])
        .str("player_id", &player);
    let obj = obj
        .raw("name", display_name(db, head, &player, names)?)
        .raw("game_id", id);
    Ok((Some(obj.opt("score", score).opt("time", time).end()), result))
}

/// Whether `seat` won its match of `round` as the games stand at `head` (`TournamentComponent::won`).
fn won(db: &Connection, head: i64, [week, into, bracket, seat]: [i64; 4], round: i64) -> rusqlite::Result<bool> {
    let side = seat >> (round - 1);
    let mine = played(&row(db, head, [week, into, bracket, round, side])?);
    let theirs = played(&row(db, head, [week, into, bracket, round, side ^ 1])?);
    Ok(beats(mine, theirs, side % 2 == 0))
}

/// The decoder's rules: a group of the nine, a round of the six, a seat of the 64.
pub fn decode(event: Indexed, datum: impl Fn(usize) -> u64) -> std::result::Result<(), String> {
    let round = || (1..=ROUNDS as u64).contains(&datum(0));
    match event {
        Indexed::TournamentRegistered if datum(0) >= GROUPS as u64 => Err(format!("group {}", datum(0))),
        Indexed::TournamentEntered if !round() || datum(2) >= GROUPS as u64 || datum(4) >= 64 => {
            Err(format!("round {}, group {}, seat {}", datum(0), datum(2), datum(4)))
        }
        Indexed::TournamentRecorded | Indexed::TournamentClaimed if !round() => Err(format!("round {}", datum(0))),
        _ => Ok(()),
    }
}

/// Applies a Tournament event (`apply::event`) at block `at`: each one checked against the contract's rules.
pub(crate) fn apply(tx: &Transaction<'_>, f: &Fields, event: Indexed, at: i64) -> Result<()> {
    let (week, player) = (f.int("week"), f.padded("player"));
    let halt = |why: String| {
        Err(Error::Halt(format!(
            "{} of {player} in block {at}: {why}",
            event.name()
        )))
    };
    let seat_sql = "SELECT into_grp, bracket, seat, size FROM tournament_seats WHERE week = ?1 AND player = ?2";
    let seat = |tx: &Transaction<'_>| -> rusqlite::Result<Option<[i64; 4]>> {
        let row = |r: &rusqlite::Row| Ok([r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?]);
        tx.query_row(seat_sql, params![week, player], row).optional()
    };
    match event {
        Indexed::TournamentRegistered => {
            let (group, index) = (f.int("group"), f.int("index"));
            let sql = "SELECT count(*) FROM tournament_entrants WHERE week = ?1 AND grp = ?2";
            let next: i64 = tx.query_row(sql, params![week, group], |r| r.get(0))?;
            let sql = "INSERT INTO tournament_entrants (block, week, player, grp, idx) VALUES (?1, ?2, ?3, ?4, ?5)";
            if index != next || tx.execute(sql, params![at, week, player, group, index]).is_err() {
                return halt(format!("week {week}, index {index} of {next}, or registered already"));
            }
        }
        Indexed::TournamentDrawn => draw(tx, at, week, &f.padded("word"))?,
        Indexed::TournamentEntered => {
            let round = f.int("round");
            let given = [f.int("into"), f.int("bracket"), f.int("seat")];
            let Some([into, bracket, seat, size]) = seat(tx)?.filter(|s| s[..3] == given) else {
                return halt(format!("week {week}: {given:?}, not the draw's seat"));
            };
            let sql = "SELECT coalesce(max(round), 0) FROM tournament_games WHERE week = ?1 AND player = ?2";
            let last: i64 = tx.query_row(sql, params![week, player], |r| r.get(0))?;
            let previous = (1..round).rev().find(|&r| plays(seat, size, r)).unwrap_or(0);
            let through = previous == 0 || won(tx, at, [week, into, bracket, seat], previous)?;
            let sql = "INSERT INTO tournament_games (block, week, into_grp, bracket, round, side, player, game_id)
                       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)";
            let row = params![
                at,
                week,
                into,
                bracket,
                round,
                seat >> (round - 1),
                player,
                f.int("game_id")
            ];
            if !plays(seat, size, round) || last != previous || !through || tx.execute(sql, row).is_err() {
                return halt(format!("week {week} round {round}: a bye, out, or entered already"));
            }
        }
        Indexed::TournamentRecorded => {
            let sql = "UPDATE tournament_games SET score = ?1, time = ?2, recorded_block = ?3 WHERE week = ?4
                       AND player = ?5 AND round = ?6 AND game_id = ?7 AND recorded_block IS NULL";
            let (round, id) = (f.int("round"), f.int("game_id"));
            if tx.execute(sql, params![f.int("score"), f.int("time"), at, week, player, round, id])? != 1 {
                return halt(format!(
                    "week {week} round {round}: game {id} not entered, or recorded already"
                ));
            }
        }
        _ => {
            let sql = "SELECT max(round) FROM tournament_games WHERE week = ?1 AND player = ?2";
            let last: Option<i64> = tx.query_row(sql, params![week, player], |r| r.get(0))?;
            let (Some(last), Some([into, bracket, seat, size])) = (last, seat(tx)?) else {
                return halt(format!("week {week}: no game entered"));
            };
            let next = (last + 1..=ROUNDS).find(|&r| plays(seat, size, r));
            let (reached, champion) = match won(tx, at, [week, into, bracket, seat], last)? {
                true => next.map_or((ROUNDS, true), |r| (r, false)),
                false => (last, false),
            };
            let cobbles = if champion { CHAMPION } else { COBBLES[reached as usize] };
            let given = (f.int("reached"), f.int("champion") == 1, f.int("cobbles"));
            let sql = "INSERT INTO tournament_claims (block, week, player, reached, champion, cobbles)
                       VALUES (?1, ?2, ?3, ?4, ?5, ?6)";
            if given != (reached, champion, cobbles)
                || tx
                    .execute(sql, params![at, week, player, reached, champion, cobbles])
                    .is_err()
            {
                return halt(format!(
                    "week {week}: {given:?}; the bracket gives {:?}, or claimed already",
                    (reached, champion, cobbles)
                ));
            }
        }
    }
    Ok(())
}

/// The draw of `week` (`TournamentComponent::draw`): every registered player's seat, from the groups' counts and `word`.
fn draw(tx: &Transaction<'_>, at: i64, week: i64, word: &str) -> Result<()> {
    let sql = "INSERT INTO tournament_draws (block, week, word) VALUES (?1, ?2, ?3)";
    if tx.execute(sql, params![at, week, word]).is_err() {
        return Err(Error::Halt(format!(
            "TournamentDrawn in block {at}: week {week} drawn already"
        )));
    }
    let counts = counts(tx, week, at)?;
    let into = groups(counts);
    let word = Felt::from_hex(word).unwrap_or_default();
    let mut offsets = [0; GROUPS];
    let mut players = [0; GROUPS];
    for g in 0..GROUPS {
        offsets[g] = players[into[g]];
        players[into[g]] += counts[g];
    }
    let mut shuffles = [(0, 0); GROUPS];
    for (low, &n) in players.iter().enumerate().filter(|(_, n)| **n != 0) {
        shuffles[low] = shuffle(n as u128, Poseidon::hash_array(&[word, Felt::from(low as u64)]));
    }
    let sql = "INSERT INTO tournament_seats (block, week, player, into_grp, bracket, seat, size, players)
               SELECT ?1, ?2, player, ?3, ?4, ?5, ?6, ?7 FROM tournament_entrants WHERE week = ?2 AND grp = ?8 AND idx = ?9";
    let mut insert = tx.prepare(sql)?;
    for g in (0..GROUPS).filter(|&g| counts[g] != 0) {
        let (low, n) = (into[g], players[into[g]]);
        let (a, c) = shuffles[low];
        for index in 0..counts[g] {
            let k = if n <= 1 {
                0
            } else {
                ((a * (offsets[g] + index) as u128 + c) % n as u128) as i64
            };
            let [bracket, seat, size, _] = place(k, n);
            insert.execute(params![at, week, low as i64, bracket, seat, size, n, g as i64, index])?;
        }
    }
    Ok(())
}

/// The read of `/v1/tournament/weeks/{week}` or `/v1/tournament/weeks/{week}/brackets/{into}/{bracket}`.
pub fn route(parts: &[&str], query: &str) -> std::result::Result<Option<Read>, BadRequest> {
    let at = |value: u64| i64::try_from(value).unwrap_or(i64::MAX);
    let week = |w: &str| integer(Some(w), "week", 0, U32_MAX).map(|w| w as i64);
    Ok(Some(match parts {
        ["", "v1", "tournament", "weeks", w] => {
            let p = parameters(query, &[], &["viewer"])?;
            let (week, viewer) = (week(w)?, p.get("viewer").map(|v| player_id(v)).transpose()?);
            Box::new(move |db, served, names| week_answer(db, at(served.number), week, viewer.as_deref(), names))
        }
        ["", "v1", "tournament", "weeks", w, "brackets", into, bracket] => {
            parameters(query, &[], &[])?;
            let key = [
                week(w)?,
                integer(Some(into), "into", 0, 8)? as i64,
                integer(Some(bracket), "bracket", 0, U32_MAX)? as i64,
            ];
            Box::new(move |db, served, names| bracket_answer(db, at(served.number), key, names))
        }
        _ => return Ok(None),
    }))
}

/// The players registered in each group of `week` at `head`, Wood first.
fn counts(db: &Connection, week: i64, head: i64) -> rusqlite::Result<[i64; GROUPS]> {
    let mut counts = [0; GROUPS];
    let sql = "SELECT grp, count(*) FROM tournament_entrants WHERE week = ?1 AND block <= ?2 GROUP BY grp";
    let mut statement = db.prepare_cached(sql)?;
    for row in statement.query_map([week, head], |r| Ok((r.get::<_, i64>(0)? as usize, r.get(1)?)))? {
        let (group, count) = row?;
        counts[group.min(GROUPS - 1)] = count;
    }
    Ok(counts)
}

/// The week's registrations, whether it is drawn, the viewer's run.
fn week_answer(db: &Connection, head: i64, week: i64, viewer: Option<&str>, names: Option<&Resolver>) -> Answer {
    let counts = counts(db, week, head)?;
    let sql = "SELECT 1 FROM tournament_draws WHERE week = ?1 AND block <= ?2";
    let drawn = db
        .prepare_cached(sql)?
        .query_row([week, head], |_| Ok(()))
        .optional()?
        .is_some();
    let run = viewer.map(|v| run(db, head, week, v, names)).transpose()?.flatten();
    let obj = Obj::new()
        .raw("week", week)
        .raw("groups", list(counts.map(|c| c.to_string())));
    Ok(obj.raw("drawn", drawn).opt("run", run).end())
}

/// `player`'s run of `week` at `head`; None when they did not register.
fn run(
    db: &Connection,
    head: i64,
    week: i64,
    player: &str,
    names: Option<&Resolver>,
) -> std::result::Result<Option<String>, Failure> {
    let sql = "SELECT grp, idx FROM tournament_entrants WHERE week = ?1 AND player = ?2 AND block <= ?3";
    let found = db
        .prepare_cached(sql)?
        .query_row(params![week, player, head], |r| {
            Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?))
        })
        .optional()?;
    let Some((group, index)) = found else { return Ok(None) };
    let sql = "SELECT into_grp, bracket, seat, size, players FROM tournament_seats WHERE week = ?1 AND player = ?2
               AND block <= ?3";
    let row = |r: &rusqlite::Row| Ok([r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?]);
    let seat: Option<[i64; 5]> = db
        .prepare_cached(sql)?
        .query_row(params![week, player, head], row)
        .optional()?;
    let mut steps = Vec::new();
    if let Some([into, bracket, seat, size, _]) = seat {
        for round in 1..=ROUNDS {
            let side = seat >> (round - 1);
            let step = Obj::new().raw("round", round).raw("bye", !plays(seat, size, round));
            if !plays(seat, size, round) {
                steps.push(step.raw("own", "null").raw("theirs", "null").raw("leads", true).end());
                continue;
            }
            let (own, mine) = game(db, head, [week, into, bracket, round, side], names)?;
            let (theirs, other) = game(db, head, [week, into, bracket, round, side ^ 1], names)?;
            let leads = beats(mine, other, side % 2 == 0);
            steps.push(step.opt("own", own).opt("theirs", theirs).raw("leads", leads).end());
            if !leads {
                break;
            }
        }
    }
    let seat = seat.map(|[into, bracket, seat, size, players]| {
        let obj = Obj::new()
            .raw("into", into)
            .raw("bracket", bracket)
            .raw("seat", seat)
            .raw("size", size);
        obj.raw("brackets", place(0, players)[3]).raw("players", players).end()
    });
    let sql = "SELECT reached, champion, cobbles, block FROM tournament_claims WHERE week = ?1 AND player = ?2
               AND block <= ?3";
    let claim = |r: &rusqlite::Row| {
        let obj = Obj::new()
            .raw("reached", r.get::<_, i64>(0)?)
            .raw("champion", r.get::<_, i64>(1)? == 1);
        Ok(obj
            .raw("cobbles", r.get::<_, i64>(2)?)
            .raw("block", r.get::<_, i64>(3)?)
            .end())
    };
    let claim = db
        .prepare_cached(sql)?
        .query_row(params![week, player, head], claim)
        .optional()?;
    let obj = Obj::new()
        .str("player_id", player)
        .raw("group", group)
        .raw("index", index)
        .opt("seat", seat);
    Ok(Some(obj.raw("steps", list(steps)).opt("claim", claim).end()))
}

/// A bracket's players by seat and its games by round and side; 404 for a bracket not drawn at `head`.
fn bracket_answer(db: &Connection, head: i64, [week, into, bracket]: [i64; 3], names: Option<&Resolver>) -> Answer {
    let sql = "SELECT seat, player FROM tournament_seats WHERE week = ?1 AND into_grp = ?2 AND bracket = ?3
               AND block <= ?4 ORDER BY seat";
    let mut statement = db.prepare_cached(sql)?;
    let seats = statement.query_map(params![week, into, bracket, head], |r| {
        Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
    })?;
    let mut entrants = Vec::new();
    for seat in seats {
        let (seat, player) = seat?;
        let name = display_name(db, head, &player, names)?;
        entrants.push(
            Obj::new()
                .raw("seat", seat)
                .str("player_id", &player)
                .raw("name", name)
                .end(),
        );
    }
    if entrants.is_empty() {
        return Err(Failure::NotFound("bracket not found"));
    }
    let sql = "SELECT round, side FROM tournament_games WHERE week = ?1 AND into_grp = ?2 AND bracket = ?3
               AND block <= ?4 ORDER BY round, side";
    let mut statement = db.prepare_cached(sql)?;
    let keys = statement.query_map(params![week, into, bracket, head], |r| Ok([r.get(0)?, r.get(1)?]))?;
    let mut games = Vec::new();
    for key in keys {
        let [round, side]: [i64; 2] = key?;
        games.extend(game(db, head, [week, into, bracket, round, side], names)?.0);
    }
    let obj = Obj::new().raw("week", week).raw("into", into).raw("bracket", bracket);
    Ok(obj.raw("entrants", list(entrants)).raw("games", list(games)).end())
}
