//! The guilds (#1230, part 1; `social.md` 5.1): Guild's events applied to the tables of `guilds.sql`, each after the
//! checks the contract made (`components/guild.cairo`): one that fails is a halt, a contract the indexer does not know.
//! Every row is kept at its event's position, so a read as of a block (the routes, part 1b) sees the guilds then.

use paved_chain::events::Indexed;
use rusqlite::{Connection, OptionalExtension, Transaction, params};

use crate::decode::{GUILD_LEADER, GUILD_OFFICER, guild_name};
use crate::fields::Fields;
use crate::store::{Error, Result};

/// A guild's members at most (`guild/rules.cairo`'s `MAX_MEMBERS`).
pub const MAX_MEMBERS: usize = 50;
/// The ranks that accept a request and that invite (`RIGHT_ANSWER`, `RIGHT_INVITE`).
const RIGHT_ANSWER: i64 = 2;
const RIGHT_INVITE: i64 = 1;
/// `player`'s guild now (0: none), their last row's.
fn membership(db: &Connection, player: &str) -> rusqlite::Result<i64> {
    let found = db
        .prepare_cached(
            "SELECT guild_id FROM guild_members WHERE player_id = ?1 ORDER BY block DESC, tx DESC, idx DESC LIMIT 1",
        )?
        .query_row([player], |r| r.get(0))
        .optional()?;
    Ok(found.unwrap_or_default())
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
    tx: &Transaction<'_>,
    f: &Fields,
    event: Indexed,
    [at, t, i, time]: [i64; 4],
    place: &str,
) -> Result<()> {
    use Indexed::*;
    let guild = f.int("guild_id");
    let halt = |why: String| Err(Error::Halt(format!("{} of guild {guild} {place}: {why}", event.name())));
    let row = |player: &str, guild: i64, rank: i64, joined: i64| -> Result<()> {
        tx.prepare_cached(
            "INSERT INTO guild_members (block, tx, idx, player_id, guild_id, rank, joined_time) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
        )?
        .execute(params![at, t, i, player, guild, rank, joined])?;
        Ok(())
    };
    let settings = || -> Result<()> {
        let [emblem, join_type] = [f.int("emblem"), f.int("join_type")];
        tx.prepare_cached(
            "INSERT INTO guild_settings (block, tx, idx, guild_id, emblem, join_type, min_level, min_crowns)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
        )?
        .execute(params![
            at,
            t,
            i,
            guild,
            emblem,
            join_type,
            f.int("min_level"),
            f.int("min_crowns")
        ])?;
        Ok(())
    };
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
        let taken = tx
            .prepare_cached("SELECT guild_id FROM guilds WHERE name_key = ?1 AND disbanded_block IS NULL")?
            .query_row([&key], |r| r.get::<_, i64>(0))
            .optional()?;
        if let Some(taken) = taken {
            return halt(format!("the name {name:?} is guild {taken}'s"));
        }
        tx.prepare_cached(
            "INSERT INTO guilds (guild_id, name, name_key, created_block, created_time) VALUES (?1, ?2, ?3, ?4, ?5)",
        )?
        .execute(params![guild, name, key, at, time])?;
        settings()?;
        return row(&leader, guild, GUILD_LEADER as i64, time);
    }
    let live = tx
        .prepare_cached("SELECT 1 FROM guilds WHERE guild_id = ?1 AND disbanded_block IS NULL")?
        .exists([guild])?;
    if !live {
        return halt("no such guild".into());
    }
    let roster = members(tx, guild)?;
    let leader = roster.first().map(|(player, ..)| player.clone()).unwrap_or_default();
    // A member of the guild: their rank and joining time.
    let rank_of = |player: &str| {
        roster
            .iter()
            .find(|(p, ..)| p == player)
            .map(|(_, rank, joined)| (*rank, *joined))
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
            let (join_type, min_level): (i64, i64) = tx
                .prepare_cached(
                    "SELECT join_type, min_level FROM guild_settings WHERE guild_id = ?1
                     ORDER BY block DESC, tx DESC, idx DESC",
                )?
                .query_row([guild], |r| Ok((r.get(0)?, r.get(1)?)))?;
            // An open join or an accepted request meets the guild's level (`check_requirements`): the player's level is
            // their last XpGained's (1 with no XP, `level_of(0)`). The crowns are not checked: they are the Matchmaker's
            // league count (its holds, season resets and operator's sets), a contract this indexer does not read.
            if via != 3 && min_level > 1 {
                let level: i64 = tx
                    .prepare_cached(
                        "SELECT level FROM xp_gains WHERE player_id = ?1 ORDER BY block DESC, tx DESC, idx DESC LIMIT 1",
                    )?
                    .query_row([&player], |r| r.get(0))
                    .optional()?
                    .unwrap_or(1);
                if level < min_level {
                    return halt(format!("{player} is level {level}, under the guild's {min_level}"));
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
            let refused = if kicked {
                !rank_of(&actor).is_some_and(|(by, _)| by >= GUILD_OFFICER as i64 && by > rank)
            } else {
                rank == GUILD_LEADER as i64
            };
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
                return halt(format!(
                    "{by} (rank {actor}) may not move {player} from rank {old} to {new}"
                ));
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
