//! The players' search (S2, #1232 part 5): game-core's `search.ts`, answer for answer. By name, from the start of a word
//! and whatever the case, or the one player of an ID; those whose name starts with the query first. JavaScript reads a
//! string in UTF-16 code units and indexes the lowered name with the original's positions; so does this, so that the two
//! agree on every name. `services/fixtures/social-rules.json`'s `search` section holds game-core's answers.

use axum::extract::{RawQuery, State};
use axum::response::Response;
use paved_protocol::Felt;
use paved_protocol::text::js_space;
use paved_protocol::wire::players::{PlayerPlace, PlayerRanking, PublicProfile};
use paved_protocol::wire::social::{ErrorCode, Page};
use rusqlite::{OptionalExtension, params};

use crate::levels::FACTS_KEPT_S;
use crate::profiles::Row;
use crate::refusal::Refusal;
use crate::store::{self, Store, felt, hex, sql};
use crate::world::answer;
use crate::{Player, Social};

/// The most results a search answers (game-core's `SEARCH_LIMIT`).
pub const SEARCH_LIMIT: usize = 20;

/// The most players the ranking lists (game-core's `PLAYER_RANKING_LIMIT`).
pub const RANKING_LIMIT: u32 = 100;

/// The longest player ID: 64 hex digits.
const MAX_ID_DIGITS: usize = 64;

/// An ASCII letter or digit as a UTF-16 code unit: its class (1 small, 2 capital, 3 digit), 0 for anything else.
fn class(unit: u16) -> u8 {
    match u8::try_from(unit).unwrap_or(0) {
        b'a'..=b'z' => 1,
        b'A'..=b'Z' => 2,
        b'0'..=b'9' => 3,
        _ => 0,
    }
}

/// Where the words of `name` start (game-core's `wordStarts`), in UTF-16 code units: its first letter or digit, one after
/// a space or a sign, a capital after a small letter, and a run of digits after letters (or letters after digits).
pub fn word_starts(name: &[u16]) -> Vec<usize> {
    let mut starts = Vec::new();
    for (i, &unit) in name.iter().enumerate() {
        let (c, prev) = (class(unit), i.checked_sub(1).map_or(0, |p| class(name[p])));
        if c != 0 && (prev == 0 || (c == 2 && prev == 1) || ((c == 3) != (prev == 3))) {
            starts.push(i);
        }
    }
    starts
}

/// A query as the search reads it (game-core's `normalQuery`): trimmed, its runs of spaces made one, in small letters.
pub fn normal_query(query: &str) -> String {
    query
        .split(js_space)
        .filter(|w| !w.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

fn units(text: &str) -> Vec<u16> {
    text.encode_utf16().collect()
}

/// Whether `name` matches the normal query `q` (game-core's `nameMatches`): `q` starts at one of the name's word starts.
fn name_matches(name: &str, q: &[u16]) -> bool {
    let lower = units(&name.to_lowercase());
    !q.is_empty()
        && word_starts(&units(name))
            .iter()
            .any(|&i| lower.get(i..).is_some_and(|l| l.starts_with(q)))
}

/// The player ID a query names, as one form (`0x`, small hex digits, no leading zero), or `None` when the query is not
/// an ID: `0x` then 1 to 64 hex digits, whatever the case and the spaces around (game-core's `parsePlayerId`).
pub fn player_id(query: &str) -> Option<String> {
    let q = query.trim_matches(js_space);
    let digits = q.strip_prefix("0x").or_else(|| q.strip_prefix("0X"))?;
    if digits.is_empty() || digits.len() > MAX_ID_DIGITS || !digits.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let digits = digits.trim_start_matches('0').to_lowercase();
    Some(format!("0x{}", if digits.is_empty() { "0" } else { &digits }))
}

/// The felt an ID names, or `None` past the field (no player has it).
pub fn id_felt(id: &str) -> Option<Felt> {
    Felt::from_hex(id).ok().filter(|f| format!("{f:#x}") == id)
}

/// The players `query` finds among `players`, at most `limit` (game-core's `searchPlayers`): by ID, the one player of that
/// ID; else by name, those whose name starts with the query first, then the others, each group in its given order. A
/// player without a name is found by ID only.
pub fn search_players(players: &[(Felt, Option<String>)], query: &str, limit: usize) -> Vec<Felt> {
    if let Some(id) = player_id(query) {
        let id = id_felt(&id);
        let found = players.iter().map(|p| p.0).find(|&a| Some(a) == id);
        return found.into_iter().collect();
    }
    let q = normal_query(query);
    let wanted = units(&q);
    let matched: Vec<_> = players
        .iter()
        .filter_map(|(a, name)| Some((*a, name.as_deref()?)))
        .filter(|(_, name)| name_matches(name, &wanted))
        .collect();
    let first = |(_, name): &&(Felt, &str)| name.to_lowercase().starts_with(&q);
    let (head, rest): (Vec<&(Felt, &str)>, Vec<_>) = matched.iter().partition(first);
    head.into_iter().chain(rest).take(limit).map(|p| p.0).collect()
}

/// A player's kept level, 0 when never read; `?1` the player.
const LEVEL: &str = "coalesce((SELECT level FROM player_facts WHERE account = ?1), 0)";

impl Store {
    /// Keeps `account`'s facts as the indexer served them `now`: a player it does not know only when the service does
    /// (so that a stranger's address leaves no row).
    pub fn keep_facts(
        &self,
        account: Felt,
        known: bool,
        name: Option<&str>,
        level: u64,
        now: u64,
    ) -> store::Result<()> {
        let keep = "INSERT INTO player_facts SELECT ?1, ?2, ?3, ?4 WHERE ?5 OR EXISTS (SELECT 1 FROM players \
            WHERE account = ?1) ON CONFLICT (account) DO UPDATE \
            SET name = excluded.name, level = excluded.level, read_at = excluded.read_at";
        let row = params![hex(account), name, sql(level), sql(now), known];
        self.write(|db| Ok(db.execute(keep, row).map(drop)?))
    }

    /// The players the service knows whose facts were not read since `before`.
    pub fn stale(&self, before: u64) -> store::Result<Vec<Felt>> {
        let query = "SELECT p.account FROM players p LEFT JOIN player_facts f ON f.account = p.account \
            WHERE f.read_at IS NULL OR f.read_at <= ?1";
        self.read(|db| {
            let mut statement = db.prepare(query)?;
            let rows = statement.query_map([sql(before)], |r| felt(r.get(0)?))?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })
    }

    /// The players the service knows with a kept name, by ID, but those `viewer` blocks: the search's candidates.
    pub fn named(&self, viewer: Option<Felt>) -> store::Result<Vec<(Felt, Option<String>)>> {
        let query = "SELECT p.account, f.name FROM players p JOIN player_facts f ON f.account = p.account \
            WHERE f.name IS NOT NULL AND NOT EXISTS (SELECT 1 FROM blocks WHERE blocker = ?1 AND blocked = p.account) \
            ORDER BY p.account";
        let viewer = viewer.map(hex).unwrap_or_default();
        self.read(|db| {
            let mut statement = db.prepare(query)?;
            let rows = statement.query_map([viewer], |r| Ok((felt(r.get(0)?)?, r.get(1)?)))?;
            Ok(rows.collect::<rusqlite::Result<_>>()?)
        })
    }

    /// The players the service knows by their kept level, then ID (crowns are 0 until the indexer serves them, #1228):
    /// the first `RANKING_LIMIT`, and `viewer`'s place, `None` for a player it does not know.
    pub fn ranking(&self, viewer: Option<Felt>) -> store::Result<(Vec<Felt>, Option<u64>)> {
        let top = format!(
            "SELECT p.account FROM players p LEFT JOIN player_facts f ON f.account = p.account \
             ORDER BY coalesce(f.level, 0) DESC, p.account LIMIT {RANKING_LIMIT}"
        );
        let place = format!(
            "SELECT 1 + (SELECT count(*) FROM players p LEFT JOIN player_facts f ON f.account = p.account \
             WHERE coalesce(f.level, 0) > {LEVEL} OR (coalesce(f.level, 0) = {LEVEL} AND p.account < ?1)) \
             FROM players WHERE account = ?1"
        );
        self.read(|db| {
            let mut statement = db.prepare(&top)?;
            let top = statement
                .query_map([], |r| felt(r.get(0)?))?
                .collect::<rusqlite::Result<_>>()?;
            let Some(viewer) = viewer else { return Ok((top, None)) };
            let place: Option<i64> = db.query_row(&place, [hex(viewer)], |r| r.get(0)).optional()?;
            Ok((top, place.map(store::time)))
        })
    }
}

/// The indexer reads a refresh runs at once.
const REFRESH_AT_ONCE: usize = 32;

impl Social {
    /// Reads again the facts of every player the service knows kept past `FACTS_KEPT_S`, so that the search and the
    /// ranking choose among the names and levels the indexer serves now; one that cannot be read keeps its last.
    async fn refresh(&self) -> Result<(), Refusal> {
        let before = self.now().saturating_sub(FACTS_KEPT_S);
        let stale = self.db(move |store| store.stale(before)).await?;
        for chunk in stale.chunks(REFRESH_AT_ONCE) {
            let mut reads = tokio::task::JoinSet::new();
            for &account in chunk {
                let social = self.clone();
                reads.spawn(async move { social.facts(account).await.ok() });
            }
            reads.join_all().await;
        }
        Ok(())
    }

    /// `accounts`' profiles as `viewer` sees them: the indexer's facts (read again past `FACTS_KEPT_S`) and presence.
    async fn seen_profiles(&self, viewer: Option<Felt>, accounts: Vec<Felt>) -> Result<Vec<PublicProfile>, Refusal> {
        let rows = self
            .db(move |store| {
                let row = |account| {
                    let last_seen = store.last_seen(viewer, account)?;
                    let (since, is_new) = (0, false);
                    Ok(Row {
                        account,
                        since,
                        is_new,
                        last_seen,
                    })
                };
                accounts.into_iter().map(row).collect::<store::Result<Vec<Row>>>()
            })
            .await?;
        Ok(self.profiles(&rows).await)
    }
}

/// `GET /v1/players?q=`, to anyone: one page (`SEARCH_LIMIT` at most). By ID, any player the indexer knows; by name,
/// the players the service knows by their names, those kept past `FACTS_KEPT_S` read again first. A player the viewer blocks is not found; one who blocks the
/// viewer is, as their profile is (a blocked player is never told of the block).
pub async fn search(
    State(social): State<Social>,
    me: Option<Player>,
    RawQuery(query): RawQuery,
) -> Result<Response, Refusal> {
    let invalid = || Refusal::new(ErrorCode::Invalid, "the parameters are q, a query, and cursor");
    let mut q = None;
    for (key, value) in form_urlencoded::parse(query.unwrap_or_default().as_bytes()) {
        match key.as_ref() {
            "q" if q.is_none() => q = Some(value.into_owned()),
            "cursor" => {}
            _ => return Err(invalid()),
        }
    }
    let (q, viewer) = (q.ok_or_else(invalid)?, me.map(|p| p.account));
    let found = match player_id(&q) {
        Some(id) => match id_felt(&id) {
            Some(account) if social.facts(account).await?.known => {
                let status = move |store: &Store| viewer.map(|v| store.status(v, account)).transpose();
                let blocking = social.db(status).await?.is_some_and(|s| s.blocking);
                if blocking { vec![] } else { vec![account] }
            }
            _ => vec![],
        },
        None => {
            social.refresh().await?;
            let named = social.db(move |store| store.named(viewer)).await?;
            search_players(&named, &q, SEARCH_LIMIT)
        }
    };
    answer(serde_json::to_string(&Page {
        items: social.seen_profiles(viewer, found).await?,
        next: None,
    }))
}

/// `GET /v1/ranking/players`, to anyone: the players the service knows, ranked as game-core's `rankPlayers` ranks them
/// with crowns 0 (#1228 serves them); the first `RANKING_LIMIT` and the session's player's place. The levels kept past
/// `FACTS_KEPT_S` are read again first, every player's, so that the order is that of the levels the indexer serves.
pub async fn ranking(State(social): State<Social>, me: Option<Player>) -> Result<Response, Refusal> {
    let viewer = me.map(|p| p.account);
    let ranked = || social.db(move |store| store.ranking(viewer));
    let profiles = |top: Vec<Felt>| social.seen_profiles(viewer, top.into_iter().chain(viewer).collect());
    social.refresh().await?;
    let (top, place) = ranked().await?;
    let mut players = profiles(top).await?;
    let own = viewer.and_then(|_| players.pop());
    let me = place.zip(own).map(|(place, profile)| PlayerPlace { place, profile });
    answer(serde_json::to_string(&PlayerRanking { players, me }))
}
