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
/// The name candidates read first: a broad query stops once `LIST_LIMIT` pass the filters, each later read twice as
/// large (a search that the filters empty reads its candidates in about ten reads, each by the indexes).
const CHUNK: usize = 100;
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

/// The guilds `?2` names (a JSON array), and the players who were ever in one of them: written only when there is a
/// restriction (`?2` NULL otherwise), so that each read of a chunk goes by the tables' indexes, never a scan.
const ONLY: &str = "guild_id IN (SELECT value FROM json_each(?2))";
const ONLY_PLAYERS: &str = "player_id IN (SELECT player_id FROM guild_members WHERE guild_id IN
                            (SELECT value FROM json_each(?2)))";

/// The last row of each key of `table` at or before block `?1` (`n = 1`) among those `only` keeps, as a SQL common table.
fn last(table: &str, key: &str, columns: &str, only: &str) -> String {
    format!(
        "{table}_last AS (SELECT {key}, {columns}, ROW_NUMBER() OVER (PARTITION BY {key} ORDER BY block DESC, tx DESC,
         idx DESC) AS n FROM {table} WHERE block <= ?1 AND {only})"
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

/// The guilds live at the served block, by ID: every one, or those of `only` (the search's candidates), read alone.
fn listings(db: &Connection, at: &At, only: Option<&[i64]>) -> rusqlite::Result<Vec<Listing>> {
    let only = only.map(|ids| serde_json::to_string(ids).unwrap_or_default());
    let [guilds_in, players_in] = [ONLY, ONLY_PLAYERS].map(|clause| if only.is_some() { clause } else { "?2 IS NULL" });
    let settings = format!(
        "WITH {} SELECT g.guild_id, g.name, s.emblem, s.join_type, s.min_level, s.min_crowns FROM guilds g
         JOIN guild_settings_last s ON s.guild_id = g.guild_id AND s.n = 1
         WHERE g.created_block <= ?1 AND (g.disbanded_block IS NULL OR g.disbanded_block > ?1) AND {}
         ORDER BY g.guild_id",
        last(
            "guild_settings",
            "guild_id",
            "emblem, join_type, min_level, min_crowns",
            guilds_in
        ),
        guilds_in.replacen("guild_id", "g.guild_id", 1)
    );
    let mut guilds = db
        .prepare_cached(&settings)?
        .query_map(params![at.head, only], |r| {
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
        last("guild_members", "player_id", "guild_id", players_in),
        last("crowns", "player_id", "crowns, held, rolled_time", players_in)
    );
    let mut rows = db.prepare_cached(&members)?;
    let mut rows = rows.query(params![at.head, only])?;
    while let Some(r) = rows.next()? {
        if let Some(&i) = index.get(&r.get::<_, i64>(0)?) {
            guilds[i].members += 1;
            guilds[i].score += at.crowns([r.get(1)?, r.get(2)?, r.get(3)?]);
        }
    }
    let active = "SELECT json_extract(e.keys, '$[1]'), COUNT(*) FROM events e JOIN blocks b ON b.number = e.block
                  WHERE e.source = 'guild' AND e.block <= ?1 AND b.timestamp > ?3
                    AND (?2 IS NULL OR json_extract(e.keys, '$[1]') IN (SELECT printf('0x%x', value) FROM json_each(?2)))
                  GROUP BY 1";
    let mut rows = db.prepare_cached(active)?;
    let mut rows = rows.query(params![at.head, only, at.time - ACTIVE_S])?;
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

/// The search's keys of a name, kept at write time (`guild_words`): from each word's start to the name's end, lowercased,
/// and whether it is the name's own start. A query matches a name (`nameMatches`) when it starts one of its keys.
pub fn words(name: &str) -> Vec<(String, bool)> {
    let chars: Vec<char> = name.chars().collect();
    let lower: Vec<char> = name.to_lowercase().chars().collect();
    if lower.len() != chars.len() {
        return Vec::new();
    }
    let key = |i: usize| (lower[i..].iter().collect(), i == 0);
    word_starts(&chars).into_iter().map(key).collect()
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
/// query, every guild by the ranking's order. Then the filters, then the first `LIST_LIMIT`: a name's candidates are
/// read in the index's order, `CHUNK` first then twice as many each time, until `LIST_LIMIT` pass.
fn search(db: &Connection, at: &At, s: &Search) -> Result<String> {
    let meets_of = match &s.meets {
        Some(player) => candidate(db, at, player).map(|(level, crowns, _)| Some((level, crowns)))?,
        None => None,
    };
    let keep = |g: &Listing| {
        s.join_type.is_none_or(|j| g.settings[1] == j)
            && meets_of.is_none_or(|p| meets(g, p))
            && (s.members.0..=s.members.1).contains(&g.members)
    };
    let q = s.query.split_whitespace().collect::<Vec<_>>().join(" ").to_lowercase();
    let mut kept: Vec<Listing> = Vec::new();
    if q.is_empty() {
        let mut all = listings(db, at, None)?;
        rank(&mut all);
        kept.extend(all.into_iter().filter(keep).take(LIST_LIMIT));
    } else {
        // The candidates, from the index: the tag's guild, or the names one of whose keys the query starts.
        let found: Vec<i64> = if s.query.trim().starts_with('#') {
            parse_tag(&s.query).into_iter().collect()
        } else {
            let keys = "SELECT guild_id FROM guild_words WHERE word >= ?1 AND word < ?1 || char(1114111)
                        GROUP BY guild_id ORDER BY MAX(first) DESC, guild_id";
            db.prepare_cached(keys)?
                .query_map([&q], |r| r.get(0))?
                .collect::<rusqlite::Result<_>>()?
        };
        let (mut start, mut size) = (0, CHUNK);
        while start < found.len() {
            let chunk = &found[start..found.len().min(start + size)];
            (start, size) = (start + chunk.len(), size * 2);
            let order: HashMap<i64, usize> = chunk.iter().enumerate().map(|(i, &id)| (id, i)).collect();
            let mut live = listings(db, at, Some(chunk))?;
            live.sort_by_key(|g| order.get(&g.id).copied());
            kept.extend(live.into_iter().filter(keep).take(LIST_LIMIT - kept.len()));
            if kept.len() == LIST_LIMIT {
                break;
            }
        }
    }
    let found: Vec<Value> = kept.iter().map(Listing::json).collect();
    Ok(json!({"guilds": found}).to_string())
}

/// `GuildSuggestionsAnswer`: the guilds `player` may apply to (`mayApply`: not theirs, not Invite only, not full, their
/// requirements met), the most active first, then by score, then the lowest ID.
fn suggestions(db: &Connection, at: &At, player: &str) -> Result<String> {
    let (level, crowns, guild) = candidate(db, at, player)?;
    let mut guilds = listings(db, at, None)?;
    guilds.retain(|g| {
        g.id != guild && g.settings[1] != INVITE_ONLY && g.members < MAX_MEMBERS as i64 && meets(g, (level, crowns))
    });
    guilds.sort_by(|a, b| (b.active, b.score, a.id).cmp(&(a.active, a.score, b.id)));
    let found: Vec<Value> = guilds.iter().take(LIST_LIMIT).map(Listing::json).collect();
    Ok(json!({"player_id": player, "guilds": found}).to_string())
}

/// `GuildRankingAnswer` (the first `LIST_LIMIT`), or `GuildPlaceAnswer` for `place` (404 for no live guild).
fn ranking(db: &Connection, at: &At, place: Option<i64>) -> Result<String> {
    let mut guilds = listings(db, at, None)?;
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
    fn a_name_is_keyed_from_each_word_s_start_and_a_tag_read_by_its_digits() {
        // game-core's examples (`social.test.ts`): "newt" and "46" start keys of "ChillyNewt46", "ewt" none.
        let keys = |name: &str| {
            let keys = words(name)
                .into_iter()
                .map(|(w, first)| if first { format!("{w}*") } else { w });
            keys.collect::<Vec<_>>().join(",")
        };
        assert_eq!(keys("ChillyNewt46"), "chillynewt46*,newt46,46");
        assert_eq!(keys("Old Tom Cobble"), "old tom cobble*,tom cobble,cobble");
        assert_eq!(keys("millstone_mara"), "millstone_mara*,mara");
        assert_eq!(keys("_kestrel.eth"), "kestrel.eth,eth");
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
