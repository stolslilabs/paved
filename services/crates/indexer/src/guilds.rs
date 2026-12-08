//! The guilds (#1230, part 1; `social.md` 5.1): Guild's events applied to the tables of `guilds.sql`, each after the
//! checks the contract made (`components/guild.cairo`): one that fails is a halt, a contract the indexer does not know.
//! The Matchmaker's events keep the villages' crowns and the seasons' clock (`crowns.sql`) a guild's requirements read.
//! Every row is kept at its event's position, so a read as of a block (the routes, part 1b) sees the guilds then.

use paved_chain::events::Indexed;
use rusqlite::{Connection, OptionalExtension, Transaction, params};

use crate::decode::{GUILD_LEADER, GUILD_OFFICER, guild_name};
use crate::fields::Fields;
use crate::seasons;
use crate::store::{Error, Result};

/// A guild's members at most (`guild/rules.cairo`'s `MAX_MEMBERS`).
pub const MAX_MEMBERS: usize = 50;
/// The ranks that accept a request and that invite (`RIGHT_ANSWER`, `RIGHT_INVITE`).
const RIGHT_ANSWER: i64 = 2;
const RIGHT_INVITE: i64 = 1;
/// The first column of `sql`'s first row for `key`, if any.
fn one(db: &Connection, sql: &str, key: impl rusqlite::ToSql) -> rusqlite::Result<Option<i64>> {
    db.prepare_cached(sql)?.query_row([key], |r| r.get(0)).optional()
}

/// Whether the deployment names the Matchmaker, whose Crowns events fill `crowns` (`crowns.sql`).
pub(crate) fn matchmaker(db: &Connection) -> rusqlite::Result<bool> {
    db.prepare_cached("SELECT 1 FROM meta WHERE key = 'addresses' AND json_extract(value, '$.matchmaker') IS NOT NULL")?
        .exists([])
}

/// A village's last `crowns` row: its count, its hold and when it was last rolled (all 0 before its first).
fn village(db: &Connection, player: &str) -> rusqlite::Result<(i64, i64, i64)> {
    let last =
        "SELECT crowns, held, rolled_time FROM crowns WHERE player_id = ?1 ORDER BY block DESC, tx DESC, idx DESC";
    let row = db
        .prepare_cached(last)?
        .query_row([player], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)));
    Ok(row.optional()?.unwrap_or_default())
}

/// Applies one of the Matchmaker's events at `[block, tx, idx, time]`: the clock, or each village's count and hold after
/// it, and its time when its call rolled the village into the season (`roll_village`: a draw, a settlement, a set, a
/// release, a season's close; not an attack's start, whose hold rolls nothing).
pub(crate) fn crowns(tx: &Transaction, f: &Fields, event: Indexed, [at, t, i, time]: [i64; 4]) -> Result<()> {
    use Indexed::*;
    if event == SeasonClockSet {
        tx.prepare_cached("INSERT INTO season_clocks VALUES (?1, ?2, ?3, ?4)")?
            .execute(params![at, t, i, f.int("start")])?;
        return Ok(());
    }
    // Each village, its new count and its new hold (None: unchanged).
    let changes = match event {
        CrownsSettled => vec![
            ("attacker", Some(f.int("attacker_crowns")), None),
            ("defender", Some(f.int("defender_crowns")), None),
        ],
        OpponentDrawn => vec![("attacker", None, None), ("opponent", None, None)],
        CrownsSet => vec![("village", Some(f.int("crowns")), None)],
        CrownsHeld => vec![("village", Some(f.int("crowns")), Some(f.int("held")))],
        CrownsReleased => vec![("village", Some(f.int("crowns")), Some(0))],
        _ => vec![("village", None, None)],
    };
    for (name, count, held) in changes {
        let player = f.padded(name);
        let (was, hold, rolled) = village(tx, &player)?;
        let (rolled, count) = (if event == CrownsHeld { rolled } else { time }, count.unwrap_or(was));
        let held = held.unwrap_or(hold);
        tx.prepare_cached("INSERT OR REPLACE INTO crowns VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)")?
            .execute(params![at, t, i, player, count, held, rolled, time])?;
        crate::ranking::follow(tx, &player, [count, held, rolled], [at, t, i])?;
    }
    Ok(())
}

/// `player`'s guild now (0: none), their last row's.
fn membership(db: &Connection, player: &str) -> rusqlite::Result<i64> {
    let last = "SELECT guild_id FROM guild_members WHERE player_id = ?1 ORDER BY block DESC, tx DESC, idx DESC LIMIT 1";
    Ok(one(db, last, player)?.unwrap_or_default())
}

/// The members of `guild` now (each player whose last row names it), with their rank and joining time: by rank, then
/// the earliest joined first.
fn members(db: &Connection, guild: i64) -> rusqlite::Result<Vec<(String, i64, i64)>> {
    db.prepare_cached(
        "SELECT player_id, rank, joined_time FROM guild_members m WHERE guild_id = ?1
           AND NOT EXISTS (SELECT 1 FROM guild_members later WHERE later.player_id = m.player_id
             AND (later.block, later.tx, later.idx) > (m.block, m.tx, m.idx))
         ORDER BY rank DESC, joined_time, block, tx, idx",
    )?
    .query_map([guild], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
    .collect()
}

/// Applies one of Guild's events, at `[block, tx, idx, time]`, in its block's transaction.
pub(crate) fn apply(
    tx: &Transaction,
    f: &Fields,
    event: Indexed,
    [at, t, i, time]: [i64; 4],
    place: &str,
) -> Result<()> {
    use Indexed::*;
    let guild = f.int("guild_id");
    let halt = |why: String| Err(Error::Halt(format!("{} of guild {guild} {place}: {why}", event.name())));
    let row = |player: &str, guild: i64, rank: i64, joined: i64| -> Result<()> {
        tx.prepare_cached("INSERT INTO guild_members VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)")?
            .execute(params![at, t, i, player, guild, rank, joined])?;
        Ok(())
    };
    let settings = || -> Result<()> {
        let [e, j, l, c] = ["emblem", "join_type", "min_level", "min_crowns"].map(|k| f.int(k));
        tx.prepare_cached("INSERT INTO guild_settings VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)")?
            .execute(params![at, t, i, guild, e, j, l, c])?;
        Ok(())
    };
    // Every Guild event counts in its guild's activity (`guild_lists::ACTIVE_S`); a halt rolls it back with the block.
    tx.prepare_cached("INSERT INTO guild_activity VALUES (?1, ?2, ?3, ?4, ?5)")?
        .execute(params![at, t, i, guild, time])?;
    if event == GuildCreated {
        let next: i64 = tx.query_row("SELECT COALESCE(MAX(guild_id), 0) + 1 FROM guilds", [], |r| r.get(0))?;
        if guild != next {
            return halt(format!("the next guild id is {next}"));
        }
        let leader = f.padded("leader");
        let current = membership(tx, &leader)?;
        if current != 0 {
            return halt(format!("its leader {leader} is in guild {current}"));
        }
        let name = guild_name(&f.padded("name")).unwrap_or_default();
        let key = name.to_ascii_lowercase();
        let named = "SELECT guild_id FROM guilds WHERE name_key = ?1 AND disbanded_block IS NULL";
        if let Some(taken) = one(tx, named, &key)? {
            return halt(format!("the name {name:?} is guild {taken}'s"));
        }
        tx.prepare_cached("INSERT INTO guilds VALUES (?1, ?2, ?3, ?4, ?5, NULL, NULL)")?
            .execute(params![guild, name, key, at, time])?;
        for (word, first) in crate::guild_lists::words(&name) {
            tx.prepare_cached("INSERT OR IGNORE INTO guild_words VALUES (?1, ?2, ?3, ?4)")?
                .execute(params![word, guild, first, at])?;
        }
        settings()?;
        return row(&leader, guild, GUILD_LEADER as i64, time);
    }
    let live = "SELECT 1 FROM guilds WHERE guild_id = ?1 AND disbanded_block IS NULL";
    if one(tx, live, guild)?.is_none() {
        return halt("no such guild".into());
    }
    let roster = members(tx, guild)?;
    let leader = roster.first().map(|(player, ..)| player.clone()).unwrap_or_default();
    // A member of the guild: their rank and joining time.
    let rank_of = |player: &str| {
        roster
            .iter()
            .find(|(p, ..)| p == player)
            .map(|&(_, rank, joined)| (rank, joined))
    };
    let (player, by) = (f.padded("player"), f.padded("by"));
    match event {
        GuildSettingsChanged => settings(),
        GuildDisbanded => {
            if roster.len() != 1 {
                return halt(format!("{} members, the leader must be alone", roster.len()));
            }
            tx.prepare_cached("UPDATE guilds SET disbanded_block = ?1, disbanded_time = ?2 WHERE guild_id = ?3")?
                .execute(params![at, time, guild])?;
            row(&leader, 0, 0, 0)
        }
        MemberJoined => {
            let current = membership(tx, &player)?;
            if current != 0 {
                return halt(format!("{player} is in guild {current}"));
            }
            if roster.len() >= MAX_MEMBERS {
                return halt("the guild is full".into());
            }
            let via = f.int("via");
            // An open join only into an open guild (`join_refusal`: BY_REQUEST, INVITE_ONLY otherwise).
            let (join_type, min_level, min_crowns): (i64, i64, i64) = tx
                .prepare_cached(
                    "SELECT join_type, min_level, min_crowns FROM guild_settings WHERE guild_id = ?1
                     ORDER BY block DESC, tx DESC, idx DESC",
                )?
                .query_row([guild], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
            // An open join or an accepted request meets the guild's level (`check_requirements`): the player's level is
            // their last XpGained's (1 with no XP, `level_of(0)`).
            if via != 3 && min_level > 1 {
                let last =
                    "SELECT level FROM xp_gains WHERE player_id = ?1 ORDER BY block DESC, tx DESC, idx DESC LIMIT 1";
                let level = one(tx, last, &player)?.unwrap_or(1);
                if level < min_level {
                    return halt(format!("{player} is level {level}, under the guild's {min_level}"));
                }
            }
            // And its crowns, the Matchmaker's view at the join (`league(player).crowns`: the count rolled into the
            // season now, so reset if a season ended since its last roll), when the deployment names the Matchmaker
            // (without it, the indexer cannot tell).
            if via != 3 && min_crowns > 0 && matchmaker(tx)? {
                let (count, held, rolled) = village(tx, &player)?;
                let clock = "SELECT start FROM season_clocks ORDER BY block DESC, tx DESC, idx DESC LIMIT 1";
                let start: i64 = tx.query_row(clock, [], |r| r.get(0)).optional()?.unwrap_or(0);
                let unsigned = |n: i64| u64::try_from(n).unwrap_or_default();
                let crowns = seasons::crowns_at(count, held, unsigned(rolled), unsigned(start), unsigned(time));
                if crowns < min_crowns {
                    return halt(format!("{player} has {crowns} crowns, under the guild's {min_crowns}"));
                }
            }
            let allowed = match via {
                1 => by == player && join_type == 1,
                2 => rank_of(&by).is_some_and(|(rank, _)| rank >= RIGHT_ANSWER),
                _ => rank_of(&by).is_some_and(|(rank, _)| rank >= RIGHT_INVITE),
            };
            if !allowed {
                return halt(format!("{by} may not let {player} in (way {via})"));
            }
            row(&player, guild, 0, time)
        }
        MemberLeft | MemberKicked => {
            let Some((rank, _)) = rank_of(&player) else {
                return halt(format!("{player} is not a member"));
            };
            let kicked = event == MemberKicked;
            let actor = if kicked { by } else { player.clone() };
            // A kick by an Officer or above, over the kicked; a leave by anyone but the Leader.
            let may = |(by, _): (i64, i64)| by >= GUILD_OFFICER as i64 && by > rank;
            let refused = (kicked && !rank_of(&actor).is_some_and(may)) || (!kicked && rank == GUILD_LEADER as i64);
            if refused {
                return halt(format!("{actor} may not remove {player} (rank {rank})"));
            }
            row(&player, 0, 0, 0)
        }
        RankChanged => {
            let new = f.int("rank");
            let (Some((old, joined)), Some((actor, _))) = (rank_of(&player), rank_of(&by)) else {
                return halt(format!("{player} or {by} is not a member"));
            };
            if (new - old).abs() != 1 || actor < GUILD_OFFICER as i64 || actor <= old.max(new) {
                return halt(format!("{by} (rank {actor}) may not move {player} from {old} to {new}"));
            }
            row(&player, guild, new, joined)
        }
        LeaderChanged => {
            let (from, to) = (f.padded("from"), f.padded("to"));
            let (Some(old), Some(heir)) = (rank_of(&from), rank_of(&to)) else {
                return halt(format!("{from} or {to} is not a member"));
            };
            if from != leader || to == from {
                return halt(format!("{from} is not the leader, or hands the guild to themself"));
            }
            row(&from, guild, GUILD_OFFICER as i64, old.1)?;
            row(&to, guild, GUILD_LEADER as i64, heir.1)
        }
        RotationClaimed => {
            let heir = f.padded("heir");
            if rank_of(&heir).is_none() || rank_of(&by).is_none() {
                return halt(format!("{heir} or {by} is not a member"));
            }
            Ok(())
        }
        _ => Ok(()),
    }
}
