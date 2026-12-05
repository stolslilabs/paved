//! The guilds' lists (#1230, part 2): the search, the suggestions, the ranking and a guild's place, each read as of the
//! served block and its time, by game-core's rules (`social/guild.ts`: `searchGuilds` and `filterGuilds`,
//! `suggestGuilds`, `rankGuilds`, `guildPlace`; `social/search.ts`: `wordStarts`). A guild's score is the sum of its
//! members' crowns, `league(member).crowns` at the served time (`seasons.rs`); its activity is its Guild events of the
//! last week (`social.md` 5.1).

use std::collections::HashMap;

use rusqlite::{Connection, OptionalExtension, params};
use serde_json::{Value, json};

use crate::api::{BadRequest, Failure, Read, integer, parameters};
use crate::guilds::{MAX_MEMBERS, matchmaker};
use crate::seasons::crowns_at;

type Result<T> = std::result::Result<T, Failure>;

/// The most guilds a search or a list answers (`GUILD_LIST_LIMIT`).
pub const LIST_LIMIT: usize = 30;
/// The window a guild's activity is counted over: a week, in seconds.
pub const ACTIVE_S: i64 = 7 * 86_400;
/// The tags' digits (`guildTag`): a tag is `#` then the guild's ID in base 14.
const TAG_DIGITS: &str = "0289PYLQGRJCUV";
/// Invite only: a guild no one may apply to (`join_type` 3).
const INVITE_ONLY: i64 = 3;

/// A guild as the lists show it (`GuildListingRow`): its settings in force, members, score and activity.
#[derive(Default)]
struct Listing {
    id: i64,
    name: String,
    /// Emblem, join type, minimum level, minimum crowns.
    settings: [i64; 4],
    members: i64,
    score: i64,
    active: i64,
}

impl Listing {
    fn json(&self) -> Value {
        let [emblem, join_type, min_level, min_crowns] = self.settings;
        json!({"guild_id": self.id, "name": self.name, "emblem": emblem, "join_type": join_type, "min_level": min_level,
            "min_crowns": min_crowns, "members": self.members, "score": self.score, "active": self.active})
    }
}

/// The last row of each key of `table` at or before block `?1` (`n = 1`), as a SQL common table.
fn last(table: &str, key: &str, columns: &str) -> String {
    format!(
        "{table}_last AS (SELECT {key}, {columns}, ROW_NUMBER() OVER (PARTITION BY {key} ORDER BY block DESC, tx DESC,
         idx DESC) AS n FROM {table} WHERE block <= ?1)"
    )
}

/// The served view: block and time, the season clock's start, whether crowns are indexed (the Matchmaker).
struct At {
    head: i64,
    time: i64,
    start: u64,
    crowns: bool,
}

impl At {
    fn read(db: &Connection, head: i64, time: i64) -> rusqlite::Result<At> {
        let clock = "SELECT start FROM season_clocks WHERE block <= ?1 ORDER BY block DESC, tx DESC, idx DESC LIMIT 1";
        let start: Option<i64> = db.prepare_cached(clock)?.query_row([head], |r| r.get(0)).optional()?;
        let start = u64::try_from(start.unwrap_or_default()).unwrap_or_default();
        Ok(At {
            head,
            time,
            start,
            crowns: matchmaker(db)?,
        })
    }

    /// `league(player).crowns` at the served time from a village's last row: count, hold, last roll.
    fn crowns(&self, [count, held, rolled]: [i64; 3]) -> i64 {
        let unsigned = |n: i64| u64::try_from(n).unwrap_or_default();
        crowns_at(count, held, unsigned(rolled), self.start, unsigned(self.time))
    }
}

/// Every guild live at the served block, by ID.
fn listings(db: &Connection, at: &At) -> rusqlite::Result<Vec<Listing>> {
    let settings = format!(
        "WITH {} SELECT g.guild_id, g.name, s.emblem, s.join_type, s.min_level, s.min_crowns FROM guilds g
         JOIN guild_settings_last s ON s.guild_id = g.guild_id AND s.n = 1
         WHERE g.created_block <= ?1 AND (g.disbanded_block IS NULL OR g.disbanded_block > ?1) ORDER BY g.guild_id",
        last("guild_settings", "guild_id", "emblem, join_type, min_level, min_crowns")
    );
    let mut guilds = db
        .prepare_cached(&settings)?
        .query_map([at.head], |r| {
            let (id, name, settings) = (r.get(0)?, r.get(1)?, [r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?]);
            Ok(Listing {
                id,
                name,
                settings,
                ..Default::default()
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let index: HashMap<i64, usize> = guilds.iter().enumerate().map(|(i, g)| (g.id, i)).collect();
    // Each member's guild and their village's last row.
    let members = format!(
        "WITH {}, {} SELECT m.guild_id, COALESCE(c.crowns, 0), COALESCE(c.held, 0), COALESCE(c.rolled_time, 0)
         FROM guild_members_last m LEFT JOIN crowns_last c ON c.player_id = m.player_id AND c.n = 1
         WHERE m.n = 1 AND m.guild_id <> 0",
        last("guild_members", "player_id", "guild_id"),
        last("crowns", "player_id", "crowns, held, rolled_time")
    );
    let mut rows = db.prepare_cached(&members)?;
    let mut rows = rows.query([at.head])?;
    while let Some(r) = rows.next()? {
        if let Some(&i) = index.get(&r.get::<_, i64>(0)?) {
            guilds[i].members += 1;
            guilds[i].score += at.crowns([r.get(1)?, r.get(2)?, r.get(3)?]);
        }
    }
    let active = "SELECT json_extract(e.keys, '$[1]'), COUNT(*) FROM events e JOIN blocks b ON b.number = e.block
                  WHERE e.source = 'guild' AND e.block <= ?1 AND b.timestamp > ?2 GROUP BY 1";
    let mut rows = db.prepare_cached(active)?;
    let mut rows = rows.query(params![at.head, at.time - ACTIVE_S])?;
    while let Some(r) = rows.next()? {
        let key: String = r.get(0)?;
        let id = i64::from_str_radix(key.trim_start_matches("0x"), 16).unwrap_or_default();
        if let Some(&i) = index.get(&id) {
            guilds[i].active = r.get(1)?;
        }
    }
    Ok(guilds)
}

/// A player as the rules read them (`GuildCandidate`): level, crowns (None: not indexed, not checked), guild (0: none).
fn candidate(db: &Connection, at: &At, player: &str) -> rusqlite::Result<(i64, Option<i64>, i64)> {
    let one = |sql: &str| -> rusqlite::Result<Option<[i64; 3]>> {
        let sql = format!("{sql} WHERE player_id = ?1 AND block <= ?2 ORDER BY block DESC, tx DESC, idx DESC LIMIT 1");
        let row = db
            .prepare_cached(&sql)?
            .query_row(params![player, at.head], |r| Ok([r.get(0)?, r.get(1)?, r.get(2)?]));
        row.optional()
    };
    let level = one("SELECT level, 0, 0 FROM xp_gains")?.map_or(1, |[level, ..]| level);
    let village = one("SELECT crowns, held, rolled_time FROM crowns")?.unwrap_or_default();
    let guild = one("SELECT guild_id, 0, 0 FROM guild_members")?.map_or(0, |[guild, ..]| guild);
    Ok((level, at.crowns.then(|| at.crowns(village)), guild))
}

/// Whether a player of `level` and `crowns` meets `g`'s requirements (`requirementsUnmet` is null).
fn meets(g: &Listing, (level, crowns): (i64, Option<i64>)) -> bool {
    level >= g.settings[2] && crowns.is_none_or(|c| c >= g.settings[3])
}

/// The ranking's order (`rankGuilds`): by score, then by members, then the lowest ID.
fn rank(guilds: &mut [Listing]) {
    guilds.sort_by(|a, b| (b.score, b.members, a.id).cmp(&(a.score, a.members, b.id)));
}

/// Where the words of a name start (`wordStarts`): its first letter or digit, one after a sign, a capital after a small
/// letter, a run of digits after letters and the reverse.
pub fn word_starts(name: &[char]) -> Vec<usize> {
    let alnum = |c: char| c.is_ascii_alphanumeric();
    (0..name.len())
        .filter(|&i| {
            let (c, prev) = (name[i], i.checked_sub(1).map(|p| name[p]));
            alnum(c)
                && prev.is_none_or(|p| {
                    !alnum(p)
                        || (c.is_ascii_uppercase() && p.is_ascii_lowercase())
                        || (c.is_ascii_digit() != p.is_ascii_digit())
                })
        })
        .collect()
}

/// Whether `name` matches the normal query `q` (`nameMatches`): `q` starts at the start of one of its words.
pub fn name_matches(name: &str, q: &str) -> bool {
    let chars: Vec<char> = name.chars().collect();
    let (lower, q): (Vec<char>, Vec<char>) = (name.to_lowercase().chars().collect(), q.chars().collect());
    !q.is_empty() && lower.len() == chars.len() && word_starts(&chars).iter().any(|&i| lower[i..].starts_with(&q))
}

/// The guild ID a tag names (`parseGuildTag`): with or without `#`, whatever the case; None when it is not a tag.
pub fn parse_tag(text: &str) -> Option<i64> {
    let t = text.trim().to_ascii_uppercase();
    let t = t.strip_prefix('#').unwrap_or(&t);
    if t.is_empty() || t.len() > 12 {
        return None;
    }
    t.chars()
        .try_fold(0i64, |n, c| Some(n * 14 + TAG_DIGITS.find(c)? as i64))
}

/// The search's query and filters (`GuildQuery`): a join type, a player whose requirements must be met, a member range.
struct Search {
    query: String,
    join_type: Option<i64>,
    meets: Option<String>,
    members: (i64, i64),
}

/// `GuildSearchAnswer`: by tag, the one guild; by name, those it starts first, then the others, each by ID; an empty
/// query, every guild by the ranking's order. Then the filters, then the first `LIST_LIMIT`.
fn search(db: &Connection, at: &At, s: &Search) -> Result<String> {
    let mut guilds = listings(db, at)?;
    let q = s.query.split_whitespace().collect::<Vec<_>>().join(" ").to_lowercase();
    if q.is_empty() {
        rank(&mut guilds);
    } else if s.query.trim().starts_with('#') {
        let id = parse_tag(&s.query);
        guilds.retain(|g| Some(g.id) == id);
    } else {
        guilds.retain(|g| name_matches(&g.name, &q));
        guilds.sort_by_key(|g| !g.name.to_lowercase().starts_with(&q));
    }
    let meets_of = match &s.meets {
        Some(player) => candidate(db, at, player).map(|(level, crowns, _)| Some((level, crowns)))?,
        None => None,
    };
    let found: Vec<Value> = guilds
        .iter()
        .filter(|g| s.join_type.is_none_or(|j| g.settings[1] == j))
        .filter(|g| meets_of.is_none_or(|p| meets(g, p)))
        .filter(|g| (s.members.0..=s.members.1).contains(&g.members))
        .take(LIST_LIMIT)
        .map(Listing::json)
        .collect();
    Ok(json!({"guilds": found}).to_string())
}

/// `GuildSuggestionsAnswer`: the guilds `player` may apply to (`mayApply`: not theirs, not Invite only, not full, their
/// requirements met), the most active first, then by score, then the lowest ID.
fn suggestions(db: &Connection, at: &At, player: &str) -> Result<String> {
    let (level, crowns, guild) = candidate(db, at, player)?;
    let mut guilds = listings(db, at)?;
    guilds.retain(|g| {
        g.id != guild && g.settings[1] != INVITE_ONLY && g.members < MAX_MEMBERS as i64 && meets(g, (level, crowns))
    });
    guilds.sort_by(|a, b| (b.active, b.score, a.id).cmp(&(a.active, a.score, b.id)));
    let found: Vec<Value> = guilds.iter().take(LIST_LIMIT).map(Listing::json).collect();
    Ok(json!({"player_id": player, "guilds": found}).to_string())
}

/// `GuildRankingAnswer` (the first `LIST_LIMIT`), or `GuildPlaceAnswer` for `place` (404 for no live guild).
fn ranking(db: &Connection, at: &At, place: Option<i64>) -> Result<String> {
    let mut guilds = listings(db, at)?;
    rank(&mut guilds);
    let Some(id) = place else {
        let found: Vec<Value> = guilds.iter().take(LIST_LIMIT).map(Listing::json).collect();
        return Ok(json!({"guilds": found}).to_string());
    };
    let (i, g) = guilds
        .iter()
        .enumerate()
        .find(|(_, g)| g.id == id)
        .ok_or(Failure::NotFound("guild not found"))?;
    Ok(json!({"place": i + 1, "guild": g.json()}).to_string())
}

/// The read of a list's route (`parts`: `["", "v1", "guilds", ...]`): `/v1/guilds` (the search),
/// `/v1/guilds/suggestions`, `/v1/guilds/ranking`, `/v1/guilds/{id}/place`; None for another guild route.
pub fn route(parts: &[&str], query: &str) -> std::result::Result<Option<Read>, BadRequest> {
    type List = Box<dyn FnOnce(&Connection, &At) -> Result<String> + Send>;
    let list: List = match parts {
        ["", "v1", "guilds"] => {
            let p = parameters(query, &[], &["q", "join_type", "meets", "min_members", "max_members"])?;
            let number = |name: &str, min: u64, max: u64| {
                p.get(name)
                    .map(|v| integer(Some(v), name, min, max).map(|n| n as i64))
                    .transpose()
            };
            let max = MAX_MEMBERS as u64;
            let s = Search {
                query: p.get("q").cloned().unwrap_or_default(),
                join_type: number("join_type", 1, 3)?,
                meets: p.get("meets").map(|v| crate::players::player_id(v)).transpose()?,
                members: (
                    number("min_members", 0, max)?.unwrap_or(0),
                    number("max_members", 0, max)?.unwrap_or(i64::MAX),
                ),
            };
            Box::new(move |db, at| search(db, at, &s))
        }
        ["", "v1", "guilds", "suggestions"] => {
            let p = parameters(query, &["player"], &[])?;
            let player = crate::players::player_id(p.get("player").map_or("", String::as_str))?;
            Box::new(move |db, at| suggestions(db, at, &player))
        }
        ["", "v1", "guilds", "ranking"] => {
            parameters(query, &[], &[])?;
            Box::new(|db, at| ranking(db, at, None))
        }
        ["", "v1", "guilds", id, "place"] => {
            let id = integer(Some(id), "guild_id", 1, u64::from(u32::MAX))? as i64;
            parameters(query, &[], &[])?;
            Box::new(move |db, at| ranking(db, at, Some(id)))
        }
        _ => return Ok(None),
    };
    Ok(Some(Box::new(move |db, served, _| {
        let clamp = |n: u64| i64::try_from(n).unwrap_or(i64::MAX);
        list(db, &At::read(db, clamp(served.number), clamp(served.timestamp))?)
    })))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_name_is_found_from_a_word_s_start_and_a_tag_by_its_digits() {
        // game-core's examples (`social.test.ts`): "newt" and "46" find "ChillyNewt46", "tom c" finds "Old Tom Cobble".
        for (name, q, found) in [
            ("ChillyNewt46", "newt", true),
            ("ChillyNewt46", "46", true),
            ("ChillyNewt46", "ewt", false),
            ("Old Tom Cobble", "tom c", true),
            ("millstone_mara", "mara", true),
            ("kestrel.eth", "eth", true),
            ("The Mill", "", false),
        ] {
            assert_eq!(name_matches(name, q), found, "{name} {q}");
        }
        assert_eq!(
            (parse_tag("#8"), parse_tag(" #y "), parse_tag("#20")),
            (Some(2), Some(5), Some(14))
        );
        assert_eq!(
            (parse_tag("#"), parse_tag("#A"), parse_tag("#2222222222222")),
            (None, None, None)
        );
    }
}
