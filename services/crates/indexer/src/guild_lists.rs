//! The guild search (#1230, part 2), read as of the served block and its time by game-core's rules (`social/guild.ts`:
//! `searchGuilds`, `filterGuilds`, `rankGuilds`; `social/search.ts`: `wordStarts`), a name's candidates read from the
//! index kept at write time (`guild_words`). A guild's score is the sum of its members' crowns,
//! `league(member).crowns` at the served time (`seasons.rs`).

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
/// The tags' digits (`guildTag`): a tag is `#` then the guild's ID in base 14.
const TAG_DIGITS: &str = "0289PYLQGRJCUV";

/// A guild as the search shows it (`GuildListingRow`): ID, name, settings in force (emblem, join type, minimum level,
/// minimum crowns), members, score.
struct Listing(i64, String, [i64; 4], i64, i64);

impl Listing {
    fn json(&self) -> Value {
        let Listing(id, name, [emblem, join_type, min_level, min_crowns], members, score) = self;
        json!({"guild_id": id, "name": name, "emblem": emblem, "join_type": join_type, "min_level": min_level,
            "min_crowns": min_crowns, "members": members, "score": score})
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
            let settings = [r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?];
            Ok(Listing(r.get(0)?, r.get(1)?, settings, 0, 0))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let index: HashMap<i64, usize> = guilds.iter().enumerate().map(|(i, g)| (g.0, i)).collect();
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
            guilds[i].3 += 1;
            guilds[i].4 += at.crowns([r.get(1)?, r.get(2)?, r.get(3)?]);
        }
    }
    Ok(guilds)
}

/// A player as the requirements read them: level, crowns (None: not indexed, not checked).
fn candidate(db: &Connection, at: &At, player: &str) -> rusqlite::Result<(i64, Option<i64>)> {
    let one = |sql: &str| -> rusqlite::Result<Option<[i64; 3]>> {
        let sql = format!("{sql} WHERE player_id = ?1 AND block <= ?2 ORDER BY block DESC, tx DESC, idx DESC LIMIT 1");
        let row = db
            .prepare_cached(&sql)?
            .query_row(params![player, at.head], |r| Ok([r.get(0)?, r.get(1)?, r.get(2)?]));
        row.optional()
    };
    let level = one("SELECT level, 0, 0 FROM xp_gains")?.map_or(1, |[level, ..]| level);
    let village = one("SELECT crowns, held, rolled_time FROM crowns")?.unwrap_or_default();
    Ok((level, at.crowns.then(|| at.crowns(village))))
}

/// Whether a player of `level` and `crowns` meets `g`'s requirements (`requirementsUnmet` is null).
fn meets(g: &Listing, (level, crowns): (i64, Option<i64>)) -> bool {
    level >= g.2[2] && crowns.is_none_or(|c| c >= g.2[3])
}

/// The ranking's order (`rankGuilds`): by score, then by members, then the lowest ID.
fn rank(guilds: &mut [Listing]) {
    guilds.sort_by(|a, b| (b.4, b.3, a.0).cmp(&(a.4, a.3, b.0)));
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
        Some(player) => candidate(db, at, player).map(Some)?,
        None => None,
    };
    let keep = |g: &Listing| {
        s.join_type.is_none_or(|j| g.2[1] == j)
            && meets_of.is_none_or(|p| meets(g, p))
            && (s.members.0..=s.members.1).contains(&g.3)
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
            live.sort_by_key(|g| order.get(&g.0).copied());
            kept.extend(live.into_iter().filter(keep).take(LIST_LIMIT - kept.len()));
            if kept.len() == LIST_LIMIT {
                break;
            }
        }
    }
    let found: Vec<Value> = kept.iter().map(Listing::json).collect();
    Ok(json!({"guilds": found}).to_string())
}

/// The read of the search's route, `/v1/guilds` (`parts`: the path split at `/`); None for another guild route.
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
        let keys = |name| {
            words(name)
                .into_iter()
                .map(|(w, first)| format!("{w}{}", ["", "*"][first as usize]))
        };
        let keys = |name| keys(name).collect::<Vec<_>>().join(",");
        assert_eq!(keys("ChillyNewt46"), "chillynewt46*,newt46,46");
        assert_eq!(keys("Old Tom Cobble"), "old tom cobble*,tom cobble,cobble");
        assert_eq!(keys("_kestrel.eth"), "kestrel.eth,eth");
        let tags = ["#8", " #y ", "#20", "#", "#A", "#2222222222222"].map(parse_tag);
        assert_eq!(tags, [Some(2), Some(5), Some(14), None, None, None]);
    }
}
