//! The guilds (#1230, part 1; `social.md` 5.1): Guild's events applied to the tables of `guilds.sql`, each after the
//! checks the contract made (`components/guild.cairo`): one that fails is a halt, a contract the indexer does not know.
//! Then the routes `/v1/guilds/{id}`, `/v1/guilds/{id}/log` and `/v1/players/{id}/guild`, each read as of the served
//! block (the social service authorises a write against its head).

use paved_chain::events::Indexed;
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde_json::{Value, json};

use crate::api::{BadRequest, Failure, Read, integer, parameters};
use crate::decode::{GUILD_LEADER, GUILD_OFFICER, guild_name};
use crate::fields::Fields;
use crate::store::{Error, Result};

/// A guild's members at most (`guild/rules.cairo`'s `MAX_MEMBERS`).
pub const MAX_MEMBERS: usize = 50;
/// The lines of a guild's log served: the latest (#953).
pub const LOG_KEPT: i64 = 100;
/// The ranks that accept a request and that invite (`RIGHT_ANSWER`, `RIGHT_INVITE`).
const RIGHT_ANSWER: i64 = 2;
const RIGHT_INVITE: i64 = 1;
/// After every row: what a check at the tip reads.
const TIP: i64 = i64::MAX;

/// `player`'s membership at `head`, their last row at or before it: the guild (0: none), the rank, the joining time and the
/// block of the change.
fn membership(db: &Connection, player: &str, head: i64) -> rusqlite::Result<(i64, i64, i64, i64)> {
    let found = db
        .prepare_cached(
            "SELECT guild_id, rank, joined_time, block FROM guild_members WHERE player_id = ?1 AND block <= ?2
             ORDER BY block DESC, tx DESC, idx DESC LIMIT 1",
        )?
        .query_row(params![player, head], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
        })
        .optional()?;
    Ok(found.unwrap_or_default())
}

/// The members of `guild` at `head` (each player whose last row at or before it names it): by rank, then the earliest
/// joined first.
fn members(db: &Connection, guild: i64, head: i64) -> rusqlite::Result<Vec<(String, i64, i64)>> {
    db.prepare_cached(
        "SELECT player_id, rank, joined_time FROM guild_members m WHERE guild_id = ?1 AND block <= ?2
           AND NOT EXISTS (SELECT 1 FROM guild_members later WHERE later.player_id = m.player_id AND later.block <= ?2
             AND (later.block, later.tx, later.idx) > (m.block, m.tx, m.idx))
         ORDER BY rank DESC, joined_time, block, tx, idx",
    )?
    .query_map(params![guild, head], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
    .collect()
}

/// `guild` at `head` when it is live then: its name, creation time and settings in force.
fn guild_at(db: &Connection, guild: i64, head: i64) -> rusqlite::Result<Option<(String, i64, [i64; 4])>> {
    db.prepare_cached(
        "SELECT name, created_time, emblem, join_type, min_level, min_crowns FROM guilds g JOIN guild_settings s USING (guild_id)
         WHERE guild_id = ?1 AND created_block <= ?2 AND (disbanded_block IS NULL OR disbanded_block > ?2) AND s.block <= ?2
         ORDER BY s.block DESC, s.tx DESC, s.idx DESC LIMIT 1",
    )?
    .query_row(params![guild, head], |r| {
        Ok((r.get(0)?, r.get(1)?, [r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?]))
    })
    .optional()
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
    let log =
        |kind: &str, player: Option<&str>, actor: Option<&str>, rank: Option<i64>, detail: Option<i64>| -> Result<()> {
            tx.prepare_cached(
                "INSERT INTO guild_log (block, tx, idx, guild_id, kind, player, actor, rank, detail, time)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            )?
            .execute(params![at, t, i, guild, kind, player, actor, rank, detail, time])?;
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
        let (current, ..) = membership(tx, &leader, TIP)?;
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
        row(&leader, guild, GUILD_LEADER as i64, time)?;
        return log("created", Some(&leader), Some(&leader), None, None);
    }
    if guild_at(tx, guild, TIP)?.is_none() {
        return halt("no such guild".into());
    }
    let roster = members(tx, guild, TIP)?;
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
        GuildSettingsChanged => {
            settings()?;
            log("settings", None, Some(&leader), None, None)
        }
        GuildDisbanded => {
            if roster.len() != 1 {
                return halt(format!("{} members, the leader must be alone", roster.len()));
            }
            tx.prepare_cached("UPDATE guilds SET disbanded_block = ?1, disbanded_time = ?2 WHERE guild_id = ?3")?
                .execute(params![at, time, guild])?;
            row(&leader, 0, 0, 0)?;
            log("disbanded", Some(&leader), Some(&leader), None, None)
        }
        MemberJoined => {
            let (current, ..) = membership(tx, &player, TIP)?;
            if current != 0 {
                return halt(format!("{player} is in guild {current}"));
            }
            if roster.len() >= MAX_MEMBERS {
                return halt("the guild is full".into());
            }
            let via = f.int("via");
            let allowed = match via {
                1 => by == player,
                2 => rank_of(&by).is_some_and(|(rank, _)| rank >= RIGHT_ANSWER),
                _ => rank_of(&by).is_some_and(|(rank, _)| rank >= RIGHT_INVITE),
            };
            if !allowed {
                return halt(format!("{by} may not let {player} in (way {via})"));
            }
            row(&player, guild, 0, time)?;
            log("joined", Some(&player), Some(&by), None, Some(via))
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
            row(&player, 0, 0, 0)?;
            log(
                if kicked { "kicked" } else { "left" },
                Some(&player),
                Some(&actor),
                None,
                None,
            )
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
            row(&player, guild, new, joined)?;
            log(
                if new > old { "promoted" } else { "demoted" },
                Some(&player),
                Some(&by),
                Some(new),
                None,
            )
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
            row(&to, guild, GUILD_LEADER as i64, heir.1)?;
            log("leader", Some(&to), Some(&from), None, Some(f.int("cause")))
        }
        RotationClaimed => {
            let heir = f.padded("heir");
            if rank_of(&heir).is_none() || rank_of(&by).is_none() {
                return halt(format!("{heir} or {by} is not a member"));
            }
            log("rotation_claimed", Some(&heir), Some(&by), None, None)
        }
        _ => log("rotation_cancelled", None, None, None, None),
    }
}

// --- the routes --------------------------------------------------------------------------------------------------

fn read(f: impl FnOnce(&Connection, i64) -> std::result::Result<Value, Failure> + Send + 'static) -> Read {
    Box::new(move |db, served, _| Ok(f(db, i64::try_from(served.number).unwrap_or(i64::MAX))?.to_string()))
}

/// The read of `/v1/guilds/{id}` and `/v1/guilds/{id}/log` (`parts`: the path split at `/`); None for another path.
pub fn route(parts: &[&str], query: &str) -> std::result::Result<Option<Read>, BadRequest> {
    let log = match parts {
        ["", "v1", "guilds", _] => false,
        ["", "v1", "guilds", _, "log"] => true,
        _ => return Ok(None),
    };
    let id = integer(parts.get(3).copied(), "guild_id", 1, u64::from(u32::MAX))? as i64;
    parameters(query, &[], &[])?;
    Ok(Some(if log {
        read(move |db, head| guild_log(db, id, head))
    } else {
        read(move |db, head| guild(db, id, head))
    }))
}

fn guild(db: &Connection, id: i64, head: i64) -> std::result::Result<Value, Failure> {
    let (name, created_at, [emblem, join_type, min_level, min_crowns]) =
        guild_at(db, id, head)?.ok_or(Failure::NotFound("guild not found"))?;
    let roster = members(db, id, head)?;
    let rows: Vec<Value> = roster
        .iter()
        .map(|(player, rank, joined)| json!({"player_id": player, "rank": rank, "joined_at": joined}))
        .collect();
    let leader = roster.first().map(|(player, ..)| player.as_str());
    Ok(json!({
        "guild": {"guild_id": id, "name": name, "emblem": emblem, "join_type": join_type, "min_level": min_level,
            "min_crowns": min_crowns, "leader": leader, "members": roster.len(), "created_at": created_at},
        "members": rows,
    }))
}

fn guild_log(db: &Connection, id: i64, head: i64) -> std::result::Result<Value, Failure> {
    let created = db
        .prepare_cached("SELECT 1 FROM guilds WHERE guild_id = ?1 AND created_block <= ?2")?
        .query_row(params![id, head], |_| Ok(()))
        .optional()?;
    created.ok_or(Failure::NotFound("guild not found"))?;
    let mut lines = db
        .prepare_cached(
            "SELECT kind, time, block, player, actor, rank, detail FROM guild_log WHERE guild_id = ?1 AND block <= ?2
             ORDER BY block DESC, tx DESC, idx DESC LIMIT ?3",
        )?
        .query_map(params![id, head, LOG_KEPT], |r| {
            Ok(
                json!({"kind": r.get::<_, String>(0)?, "at": r.get::<_, i64>(1)?, "block": r.get::<_, i64>(2)?,
                "player": r.get::<_, Option<String>>(3)?, "actor": r.get::<_, Option<String>>(4)?,
                "rank": r.get::<_, Option<i64>>(5)?, "detail": r.get::<_, Option<i64>>(6)?}),
            )
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    lines.reverse();
    Ok(json!({"guild_id": id, "log": lines}))
}

/// `/v1/players/{id}/guild`'s rows: the player's membership at `head`, null in no guild.
pub(crate) fn player_guild(db: &Connection, head: i64, player: &str) -> std::result::Result<String, Failure> {
    let (id, rank, joined_at, since) = membership(db, player, head)?;
    let found = if id == 0 { None } else { guild_at(db, id, head)? };
    let membership = found.map(|(name, _, [emblem, ..])| {
        json!({"guild_id": id, "name": name, "emblem": emblem, "rank": rank, "joined_at": joined_at, "since_block": since})
    });
    Ok(json!({"player_id": player, "membership": membership}).to_string())
}
