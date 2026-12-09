//! The guilds' routes (#1230, part 1b): `/v1/guilds/{id}`, `/v1/guilds/{id}/log` and `/v1/players/{id}/guild`, each read
//! as of the served block from the tables of `guilds.sql` (the social service authorises a write against the head the
//! answer names). The log has no table: it is Guild's events of the `events` table, the latest `LOG_KEPT`;
//! `?kinds=membership` keeps only the membership changes (creation, joining, leave, kick), so the last one is always
//! served (the social service checks a guild's epochs against it).

use paved_chain::events::Indexed;
use rusqlite::{Connection, OptionalExtension, params};
use serde_json::{Value, json};

use crate::api::{BadRequest, Failure, Read, integer, parameters};
use crate::fields::Fields;

type Result<T> = std::result::Result<T, Failure>;

/// The lines of a guild's log served: the latest (`GUILD_LOG_KEPT`, #953).
pub const LOG_KEPT: i64 = 100;

/// `player`'s membership at `head`, their last row at or before it: guild (0: none), rank, joining time, block.
fn membership(db: &Connection, player: &str, head: i64) -> rusqlite::Result<[i64; 4]> {
    let last = "SELECT guild_id, rank, joined_time, block FROM guild_members WHERE player_id = ?1 AND block <= ?2
                ORDER BY block DESC, tx DESC, idx DESC LIMIT 1";
    let row = db.prepare_cached(last)?.query_row(params![player, head], |r| {
        Ok([r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?])
    });
    Ok(row.optional()?.unwrap_or_default())
}

/// `guild` at `head` if it is live then: its name, creation time, and settings in force (emblem, join type, minimum
/// level, minimum crowns).
fn live(db: &Connection, guild: i64, head: i64) -> rusqlite::Result<Option<(String, i64, [i64; 4])>> {
    db.prepare_cached(
        "SELECT name, created_time, emblem, join_type, min_level, min_crowns FROM guilds JOIN guild_settings s USING (guild_id)
         WHERE guild_id = ?1 AND created_block <= ?2 AND (disbanded_block IS NULL OR disbanded_block > ?2) AND s.block <= ?2
         ORDER BY s.block DESC, s.tx DESC, s.idx DESC LIMIT 1",
    )?
    .query_row(params![guild, head], |r| {
        Ok((r.get(0)?, r.get(1)?, [r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?]))
    })
    .optional()
}

/// The read of a guild's route (`parts`: the path split at `/`, `["", "v1", "guilds", ...]`), the lists' first
/// (`guild_lists.rs`); None when there is none.
pub fn route(parts: &[&str], query: &str) -> std::result::Result<Option<Read>, BadRequest> {
    if let Some(list) = crate::guild_lists::route(parts, query)? {
        return Ok(Some(list));
    }
    let log = match parts {
        ["", "v1", "guilds", _] => false,
        ["", "v1", "guilds", _, "log"] => true,
        _ => return Ok(None),
    };
    let id = integer(parts.get(3).copied(), "guild_id", 1, u64::from(u32::MAX))? as i64;
    let optional: &[&str] = if log { &["kinds"] } else { &[] };
    let kinds = parameters(query, &[], optional)?;
    let membership = match kinds.get("kinds").map(String::as_str) {
        None => false,
        Some("membership") => true,
        Some(_) => return Err(BadRequest("kinds must be membership".into())),
    };
    Ok(Some(Box::new(move |db, served, _| {
        let head = i64::try_from(served.number).unwrap_or(i64::MAX);
        if log {
            guild_log(db, id, head, membership)
        } else {
            guild(db, id, head)
        }
    })))
}

/// `GuildAnswer`: the guild and its members (by rank, then the earliest joined first); 404 when not live.
fn guild(db: &Connection, id: i64, head: i64) -> Result<String> {
    let (name, created_at, [emblem, join_type, min_level, min_crowns]) =
        live(db, id, head)?.ok_or(Failure::NotFound("guild not found"))?;
    let members = db
        .prepare_cached(
            "SELECT player_id, rank, joined_time FROM guild_members m WHERE guild_id = ?1 AND block <= ?2
               AND NOT EXISTS (SELECT 1 FROM guild_members later WHERE later.player_id = m.player_id
                 AND later.block <= ?2 AND (later.block, later.tx, later.idx) > (m.block, m.tx, m.idx))
             ORDER BY rank DESC, joined_time, block, tx, idx",
        )?
        .query_map(params![id, head], |r| {
            Ok(json!({"player_id": r.get::<_, String>(0)?, "rank": r.get::<_, i64>(1)?, "joined_at": r.get::<_, i64>(2)?}))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let leader = members.first().map_or(Value::Null, |m| m["player_id"].clone());
    let guild = json!({"guild_id": id, "name": name, "emblem": emblem, "join_type": join_type, "min_level": min_level,
        "min_crowns": min_crowns, "leader": leader, "members": members.len(), "created_at": created_at});
    Ok(json!({"guild": guild, "members": members}).to_string())
}

/// `GuildLogAnswer`: the latest `LOG_KEPT` of the guild's own events at `head` (not the Joust's, also Guild's, whose
/// first key is a week) (`membership`: of its membership changes only),
/// oldest first; 404 for a guild not created.
fn guild_log(db: &Connection, id: i64, head: i64, membership: bool) -> Result<String> {
    let created = "SELECT 1 FROM guilds WHERE guild_id = ?1 AND created_block <= ?2";
    db.prepare_cached(created)?
        .query_row(params![id, head], |_| Ok(()))
        .optional()?
        .ok_or(Failure::NotFound("guild not found"))?;
    let mut lines = Vec::new();
    let mut events = db.prepare_cached(
        "SELECT e.block, e.tx, e.idx, e.name, e.keys, e.data, b.timestamp FROM events e JOIN blocks b ON b.number = e.block
         WHERE e.source = 'guild' AND json_extract(e.keys, '$[1]') = ?1 AND e.block <= ?2
           AND e.name IN ('GuildCreated', 'GuildSettingsChanged', 'GuildDisbanded', 'MemberJoined', 'MemberLeft',
             'MemberKicked', 'RankChanged', 'LeaderChanged', 'RotationClaimed', 'RotationCancelled')
           AND (?4 = 0 OR e.name IN ('GuildCreated', 'MemberJoined', 'MemberLeft', 'MemberKicked'))
         ORDER BY e.block DESC, e.tx DESC, e.idx DESC LIMIT ?3",
    )?;
    let mut rows = events.query(params![format!("{id:#x}"), head, LOG_KEPT, membership])?;
    while let Some(r) = rows.next()? {
        let (at, name, keys, data): (i64, String, String, String) = (r.get(0)?, r.get(3)?, r.get(4)?, r.get(5)?);
        let Some(event) = Indexed::ALL.iter().copied().find(|e| e.name() == name) else {
            continue;
        };
        let felts = |text: &str| serde_json::from_str::<Vec<String>>(text).unwrap_or_default();
        let f = Fields::read(event, &felts(&keys), &felts(&data));
        let (player, by) = (Some(f.padded("player")), Some(f.padded("by")));
        use Indexed::*;
        // kind, who did it, on whom, a rank, a detail (a join's way, a leader change's cause).
        let (kind, actor, target, rank, detail) = match event {
            GuildCreated => ("created", Some(f.padded("leader")), None, None, None),
            GuildSettingsChanged => ("settings", None, None, None, None),
            GuildDisbanded => ("disbanded", None, None, None, None),
            MemberJoined => ("joined", player, by, None, Some(f.int("via"))),
            MemberLeft => ("left", player, None, None, None),
            MemberKicked => ("kicked", by, player, None, None),
            RankChanged => {
                // Up or down from the player's rank just before the event (the apply step allows one rank either way).
                let before = "SELECT rank FROM guild_members WHERE player_id = ?1 AND (block, tx, idx) < (?2, ?3, ?4)
                              ORDER BY block DESC, tx DESC, idx DESC LIMIT 1";
                let position = params![f.padded("player"), at, r.get::<_, i64>(1)?, r.get::<_, i64>(2)?];
                let was: i64 = db.prepare_cached(before)?.query_row(position, |r| r.get(0))?;
                let new = f.int("rank");
                let kind = if new > was { "promoted" } else { "demoted" };
                (kind, by, player, Some(new), None)
            }
            LeaderChanged => {
                let (from, to) = (Some(f.padded("from")), Some(f.padded("to")));
                ("leader", from, to, None, Some(f.int("cause")))
            }
            RotationClaimed => ("rotation_claimed", by, Some(f.padded("heir")), None, None),
            RotationCancelled => ("rotation_cancelled", None, None, None, None),
            _ => continue,
        };
        let time: i64 = r.get(6)?;
        lines.push(
            json!({"kind": kind, "at": time, "block": at, "actor": actor, "target": target, "rank": rank,
            "detail": detail}),
        );
    }
    lines.reverse();
    Ok(json!({"guild_id": id, "log": lines}).to_string())
}

/// `PlayerGuildAnswer`'s rows: `player`'s membership at `head`, null in no guild.
pub(crate) fn player_guild(db: &Connection, head: i64, player: &str) -> Result<String> {
    let [id, rank, joined_at, since] = membership(db, player, head)?;
    let found = if id == 0 { None } else { live(db, id, head)? };
    let membership = found.map(|(name, _, [emblem, ..])| {
        json!({"guild_id": id, "name": name, "emblem": emblem, "rank": rank, "joined_at": joined_at, "since_block": since})
    });
    Ok(json!({"player_id": player, "membership": membership}).to_string())
}
