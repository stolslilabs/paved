//! The indexer's store (#1225), ported from `@paved/indexer`'s `store.ts`: one SQLite file (WAL, one writer) holding
//! the schema of `schema.sql`, the configuration it was built for (`meta`), the block log (`blocks`, the raw `events`,
//! `day_closes`) and the tables derived from the events.
//!
//! Each block is applied in one transaction, its events in block order; an event whose position (block, tx, idx) is
//! already in `events` is skipped, so applying a block twice changes nothing, and another block at a stored height is a
//! halt. Rewinding to a block F is one transaction: every row created after F goes, every row changed after F goes back.
//! Pruning forgets the headers below the kept history; the rows stay (they are the state, not a history).
//!
//! Each indexed event then fills the read tables of its family (games and podium; quests, achievements and progress;
//! economy and purchases; cobbles, packs, skins, vault, renames, attacks; guilds, crowns; the accounts' keys) after its
//! checks (`apply.rs`, `guilds.rs`).

use std::fmt;
use std::path::Path;

use paved_chain::canonical;
use paved_chain::deployment::Addresses;
use paved_chain::events::Indexed;
use paved_chain::reader::{Header, RawEvent};
use rusqlite::types::ValueRef;
use rusqlite::{Connection, OptionalExtension, params};
use serde_json::{Map, Value, json};

/// The layout of the tables: a new series (`r`), refused by the TypeScript indexer as it refuses its own schema 22. A
/// database of another version is refused when it is opened: the indexer is rebuilt from the chain, never migrated.
pub const SCHEMA_VERSION: &str = "r20";

const SCHEMA: &str = include_str!("schema.sql");
/// The tables only this indexer has (#1228: the estates, the chests, the shop, the village, the attacks' moves, the
/// ranking, the records; #1230: the guilds, the crowns, the accounts' keys; #1229: Trial, the Puzzle, the Tournament, the Joust,
/// the Expedition, the Masterpiece, the Colossus),
/// beside the TypeScript store's.
const RUST_SCHEMA: [&str; 16] = [
    include_str!("estate.sql"),
    include_str!("chests.sql"),
    include_str!("village.sql"),
    include_str!("attacks.sql"),
    include_str!("guilds.sql"),
    include_str!("crowns.sql"),
    include_str!("ranking.sql"),
    include_str!("records.sql"),
    include_str!("keys.sql"),
    include_str!("trial.sql"),
    include_str!("puzzle.sql"),
    include_str!("tournament.sql"),
    include_str!("joust.sql"),
    include_str!("expedition.sql"),
    include_str!("masterpiece.sql"),
    include_str!("colossus.sql"),
];
const DAY_SECONDS: u64 = 86_400;

/// Every table but `meta` and the `names` cache, as `Store.dump` of the TypeScript store lists them, with its order.
pub const TABLES: &[(&str, &str)] = &[
    ("players", "player_id"),
    ("games", "contract, game_id"),
    ("quests", "quest_id"),
    ("achievements", "achievement_id"),
    ("progress", "block, tx, idx"),
    ("podium", "day_id, player_id"),
    ("day_closes", "block"),
    ("purchases", "game_id"),
    ("economy_days", "day"),
    ("cobble_amounts", "block, tx, idx"),
    ("cobble_claims", "block, tx, idx"),
    ("credit_claims", "block, tx, idx"),
    ("credit_spends", "block, tx, idx"),
    ("packs", "block, tx, idx"),
    ("sales", "block, tx, idx"),
    ("pack_purchases", "block, tx, idx"),
    ("skin_prices", "block, tx, idx"),
    ("skin_purchases", "block, tx, idx"),
    ("skin_actives", "block, tx, idx"),
    ("cobble_spends", "block, tx, idx"),
    ("xp_gains", "block, tx, idx"),
    ("pvp_attacks", "attacker, id"),
    ("vault_claims", "block, tx, idx"),
    ("renames", "block, tx, idx"),
    ("events", "block, tx, idx"),
    ("blocks", "number"),
];

/// The tables only this indexer has (`estate.sql`, `chests.sql`, `village.sql`, `attacks.sql`, `ranking.sql`,
/// `records.sql`, #1228;
/// `guilds.sql`, `crowns.sql`, `keys.sql`, #1230; `trial.sql`, `puzzle.sql`, `tournament.sql`, `joust.sql`, `expedition.sql`,
/// `masterpiece.sql`, `colossus.sql`, #1229), dumped
/// after `TABLES`.
pub const RUST_TABLES: &[(&str, &str)] = &[
    ("estates", "player_id"),
    ("estate_upgrades", "block, tx, idx"),
    ("inventory_adds", "block, tx, idx, plan"),
    ("chests", "block, tx, idx"),
    ("chest_drops", "block, tx, idx"),
    ("shop_purchases", "block, tx, idx"),
    ("layouts", "block, tx, idx"),
    ("layout_activations", "block, tx, idx"),
    ("attack_moves", "block, tx, idx"),
    ("attack_ends", "block, tx, idx"),
    ("guilds", "guild_id"),
    ("guild_settings", "block, tx, idx"),
    ("guild_members", "player_id, block, tx, idx"),
    ("guild_words", "word, guild_id"),
    ("guild_activity", "block, tx, idx"),
    ("crowns", "player_id, block, tx, idx"),
    ("season_clocks", "block, tx, idx"),
    ("ranking", "player_id"),
    ("scores", "block, tx, idx"),
    ("account_keys", "block, tx, idx"),
    ("trial_games", "game_id"),
    ("trial_ends", "game_id"),
    ("trial_prizes", "kind, period"),
    ("puzzle_records", "ord"),
    ("tournament_entrants", "week, player"),
    ("tournament_draws", "week"),
    ("tournament_seats", "week, player"),
    ("tournament_games", "week, into_grp, bracket, round, side"),
    ("tournament_claims", "week, player"),
    ("joust_teams", "week, guild_id"),
    ("joust_pairings", "week"),
    ("joust_pairs", "week, guild_id"),
    ("joust_games", "week, player, game"),
    ("joust_settlements", "week, guild_id"),
    ("joust_claims", "week, player"),
    ("expedition_bags", "kind, week"),
    ("expedition_boards", "week, player"),
    ("expedition_draws", "week, player, day"),
    ("expedition_moves", "week, player, n"),
    ("expedition_claims", "week, player"),
    ("masterpiece_days", "week, day"),
    ("masterpiece_boards", "week, player"),
    ("masterpiece_opens", "week, player, day"),
    ("masterpiece_moves", "week, player, n"),
    ("masterpiece_claims", "week, player"),
    ("colossus_sites", "week"),
    ("colossus_boards", "week, board"),
    ("colossus_tiles", "week, board, x, y"),
    ("colossus_seals", "week, board, cell"),
    ("colossus_tiers", "week, tier"),
    ("colossus_completions", "week"),
    ("colossus_builders", "week, player"),
    ("colossus_claims", "week, player, block, idx"),
];

/// Every table back to block `?1`, in this order (as `store.ts`'s `rewind`): the rows created after it are deleted,
/// the rows changed after it (a game over, a retirement, a record, a settlement, an attack's end) go back.
const REWIND: &[&str] = &[
    "DELETE FROM games WHERE spawned_block > ?1",
    "UPDATE games SET over = 0, score = NULL, day_id = NULL, end_time = NULL, over_block = NULL, over_tx = NULL, \
     over_idx = NULL WHERE over_block > ?1",
    "DELETE FROM players WHERE created_block > ?1",
    "DELETE FROM quests WHERE def_block > ?1",
    "DELETE FROM achievements WHERE def_block > ?1",
    "UPDATE quests SET retired_block = NULL, retired_tx = NULL, retired_idx = NULL, retired_time = NULL \
     WHERE retired_block > ?1",
    "UPDATE achievements SET retired_block = NULL, retired_tx = NULL, retired_idx = NULL, retired_time = NULL \
     WHERE retired_block > ?1",
    "DELETE FROM progress WHERE block > ?1",
    "DELETE FROM purchases WHERE purchased_block > ?1",
    "UPDATE purchases SET score = NULL, expired = NULL, recorded_block = NULL WHERE recorded_block > ?1",
    "UPDATE purchases SET threshold = NULL, reward = NULL, settled_block = NULL WHERE settled_block > ?1",
    "DELETE FROM economy_days WHERE closed_block > ?1",
    "DELETE FROM cobble_amounts WHERE block > ?1",
    "DELETE FROM cobble_claims WHERE block > ?1",
    "DELETE FROM credit_claims WHERE block > ?1",
    "DELETE FROM credit_spends WHERE block > ?1",
    "DELETE FROM skin_actives WHERE block > ?1",
    "DELETE FROM xp_gains WHERE block > ?1",
    "DELETE FROM pvp_attacks WHERE opened_block > ?1",
    "UPDATE pvp_attacks SET status = 1, score = NULL, stars = NULL, gained = NULL, lost = NULL, finished_block = NULL, \
     finished_time = NULL WHERE finished_block > ?1",
    "DELETE FROM vault_claims WHERE block > ?1",
    "DELETE FROM renames WHERE block > ?1",
    "DELETE FROM skin_purchases WHERE block > ?1",
    "DELETE FROM cobble_spends WHERE block > ?1",
    "DELETE FROM skin_prices WHERE block > ?1",
    "DELETE FROM pack_purchases WHERE block > ?1",
    "DELETE FROM sales WHERE block > ?1",
    "DELETE FROM packs WHERE block > ?1",
    "DELETE FROM podium WHERE close_block > ?1",
    "DELETE FROM day_closes WHERE block > ?1",
    "DELETE FROM estates WHERE founded_block > ?1",
    "DELETE FROM estate_upgrades WHERE block > ?1",
    "DELETE FROM inventory_adds WHERE block > ?1",
    "DELETE FROM guilds WHERE created_block > ?1",
    "UPDATE guilds SET disbanded_block = NULL, disbanded_time = NULL WHERE disbanded_block > ?1",
    "DELETE FROM guild_settings WHERE block > ?1",
    "DELETE FROM guild_members WHERE block > ?1",
    "DELETE FROM guild_words WHERE block > ?1",
    "DELETE FROM guild_activity WHERE block > ?1",
    "DELETE FROM crowns WHERE block > ?1",
    "DELETE FROM season_clocks WHERE block > ?1",
    "DELETE FROM scores WHERE block > ?1",
    "DELETE FROM account_keys WHERE block > ?1",
    "DELETE FROM trial_games WHERE block > ?1",
    "DELETE FROM trial_ends WHERE block > ?1",
    "DELETE FROM trial_prizes WHERE block > ?1",
    "DELETE FROM puzzle_records WHERE block > ?1",
    "DELETE FROM tournament_entrants WHERE block > ?1",
    "DELETE FROM tournament_draws WHERE block > ?1",
    "DELETE FROM tournament_seats WHERE block > ?1",
    "DELETE FROM tournament_games WHERE block > ?1",
    "UPDATE tournament_games SET score = NULL, time = NULL, recorded_block = NULL WHERE recorded_block > ?1",
    "DELETE FROM tournament_claims WHERE block > ?1",
    "DELETE FROM joust_teams WHERE block > ?1",
    "DELETE FROM joust_pairings WHERE block > ?1",
    "DELETE FROM joust_pairs WHERE block > ?1",
    "DELETE FROM joust_games WHERE block > ?1",
    "UPDATE joust_games SET score = NULL, best_before = NULL, total_before = NULL, total = NULL, recorded_block = NULL, \
     recorded_tx = NULL, recorded_idx = NULL WHERE recorded_block > ?1",
    "DELETE FROM joust_settlements WHERE block > ?1",
    "DELETE FROM joust_claims WHERE block > ?1",
    "DELETE FROM expedition_bags WHERE block > ?1",
    "DELETE FROM expedition_boards WHERE block > ?1",
    "DELETE FROM expedition_draws WHERE block > ?1",
    "DELETE FROM expedition_moves WHERE block > ?1",
    "DELETE FROM expedition_claims WHERE block > ?1",
    "DELETE FROM masterpiece_days WHERE block > ?1",
    "DELETE FROM masterpiece_boards WHERE block > ?1",
    "DELETE FROM masterpiece_opens WHERE block > ?1",
    "DELETE FROM masterpiece_moves WHERE block > ?1",
    "DELETE FROM masterpiece_claims WHERE block > ?1",
    "DELETE FROM colossus_sites WHERE block > ?1",
    "DELETE FROM colossus_boards WHERE block > ?1",
    "DELETE FROM colossus_tiles WHERE block > ?1",
    "DELETE FROM colossus_seals WHERE block > ?1",
    "DELETE FROM colossus_tiers WHERE block > ?1",
    "DELETE FROM colossus_completions WHERE block > ?1",
    "DELETE FROM colossus_builders WHERE block > ?1",
    "DELETE FROM colossus_claims WHERE block > ?1",
    "DELETE FROM chests WHERE block > ?1",
    "UPDATE chests SET claimed_block = NULL, claimed_tx = NULL, claimed_idx = NULL, plan = NULL, claimed_time = NULL \
     WHERE claimed_block > ?1",
    "UPDATE chests SET opened_block = NULL, opened_tx = NULL, opened_idx = NULL, plans = NULL, cobbles = NULL, \
     opened_time = NULL WHERE opened_block > ?1",
    "DELETE FROM chest_drops WHERE block > ?1",
    "DELETE FROM shop_purchases WHERE block > ?1",
    "DELETE FROM layouts WHERE block > ?1",
    "DELETE FROM layout_activations WHERE block > ?1",
    "DELETE FROM attack_moves WHERE block > ?1",
    "DELETE FROM attack_ends WHERE block > ?1",
    "DELETE FROM events WHERE block > ?1",
    "DELETE FROM blocks WHERE number > ?1",
];

/// The top 3 of each day that ends in (`:prev`, `:time`], taken at block `:block` from the games over before it, by the
/// leaderboard's rule (D-P6-1): one row per player, best score descending, ties by the chain order of the `GameOver`.
const PODIUM: &str = "WITH best AS (
    SELECT day_id, player_id, score, over_block, over_tx, over_idx,
      ROW_NUMBER() OVER (PARTITION BY day_id, player_id ORDER BY score DESC, over_block, over_tx, over_idx) AS pr
    FROM games
    WHERE over = 1 AND over_block < :block AND day_id > 0
      AND (day_id + 1) * 86400 > :prev AND (day_id + 1) * 86400 <= :time
  ),
  ranked AS (
    SELECT day_id, player_id,
      ROW_NUMBER() OVER (PARTITION BY day_id ORDER BY score DESC, over_block, over_tx, over_idx) AS rank
    FROM best WHERE pr = 1
  )
  INSERT OR IGNORE INTO podium (day_id, player_id, rank, day_end, close_block)
  SELECT day_id, player_id, rank, (day_id + 1) * 86400, :block FROM ranked WHERE rank <= 3";

/// What the store refuses or fails with.
#[derive(Debug)]
pub enum Error {
    /// What the store holds is not the chain's (an invariant failed): the indexer stops until a human rebuilds it.
    Halt(String),
    /// A database of another schema version: `rebuild` it.
    Schema(String),
    /// A database built for another deployment, start block or chain: `rebuild` it.
    Config(String),
    Sql(rusqlite::Error),
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Halt(text) | Error::Schema(text) | Error::Config(text) => f.write_str(text),
            Error::Sql(error) => write!(f, "the database: {error}"),
        }
    }
}

impl std::error::Error for Error {}

impl From<rusqlite::Error> for Error {
    fn from(error: rusqlite::Error) -> Self {
        Error::Sql(error)
    }
}

pub type Result<T> = std::result::Result<T, Error>;

/// What a database is built for; it is never reused for another configuration.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Config {
    pub addresses: Addresses,
    /// The first block indexed (the contracts' deployment block).
    pub from: u64,
    /// The chain id of the deployment file.
    pub chain_id: String,
}

impl Config {
    /// The `meta` rows of the configuration, as `store.ts`'s `metaOf` writes them.
    fn meta(&self) -> Vec<(&'static str, String)> {
        let a = &self.addresses;
        let felt = |address: &str| canonical(address).unwrap_or_else(|| address.to_owned());
        let mut addresses = format!(
            r#"{{"challenge":{},"account":{},"missions":{},"economy":{},"collection":{}"#,
            json!(felt(&a.challenge)),
            json!(felt(&a.account)),
            json!(felt(&a.missions)),
            json!(felt(&a.economy)),
            json!(a.collection.as_deref().map(felt)),
        );
        for (name, address) in [
            ("arena", &a.arena),
            ("vault", &a.vault),
            ("avatar", &a.avatar),
            ("guild", &a.guild),
            ("matchmaker", &a.matchmaker),
            ("village", &a.village),
            ("trial", &a.trial),
            ("tournament", &a.tournament),
            ("voyage", &a.voyage),
            ("masterpiece", &a.masterpiece),
            ("colossus", &a.colossus),
        ] {
            if let Some(address) = address {
                addresses.push_str(&format!(r#","{name}":{}"#, json!(felt(address))));
            }
        }
        addresses.push('}');
        vec![
            ("chain_id", felt(&self.chain_id)),
            ("deployment", a.hash()),
            ("from_block", self.from.to_string()),
            ("addresses", addresses),
        ]
    }
}

/// An event to apply: as the node gave it, and what it is.
#[derive(Debug, Clone)]
pub struct Applied {
    pub raw: RawEvent,
    pub event: Indexed,
}

pub struct Store {
    db: Connection,
}

fn number(value: u64) -> i64 {
    i64::try_from(value).unwrap_or(i64::MAX)
}

fn header(row: &rusqlite::Row<'_>) -> rusqlite::Result<Header> {
    let unsigned = |index: usize| row.get::<_, i64>(index).map(|n| u64::try_from(n).unwrap_or(0));
    Ok(Header {
        number: unsigned(0)?,
        hash: row.get(1)?,
        parent: row.get(2)?,
        commitments: row.get(3)?,
        timestamp: unsigned(4)?,
    })
}

const HEADER: &str = "SELECT number, hash, parent, commitments, timestamp FROM blocks";

/// The schema version a database holds; None for a database without one (new).
fn schema_of(db: &Connection) -> Result<Option<String>> {
    let has_meta = db
        .query_row(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'meta'",
            [],
            |_| Ok(()),
        )
        .optional()?;
    if has_meta.is_none() {
        return Ok(None);
    }
    Ok(db
        .query_row("SELECT value FROM meta WHERE key = 'schema'", [], |row| row.get(0))
        .optional()?)
}

impl Store {
    /// Opens (or creates) the database at `path` (`:memory:` for one in memory). `rebuild`: every table is dropped first,
    /// whatever its schema (the `rebuild` command). Otherwise a database of another schema version is refused, before
    /// anything is created.
    pub fn open(path: impl AsRef<Path>, rebuild: bool) -> Result<Store> {
        let mut db = Connection::open(path)?;
        let found = schema_of(&db)?;
        if rebuild {
            let tx = db.transaction()?;
            let tables = tx
                .prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'")?
                .query_map([], |row| row.get::<_, String>(0))?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            for table in tables {
                tx.execute_batch(&format!("DROP TABLE \"{}\"", table.replace('"', "\"\"")))?;
            }
            tx.commit()?;
        } else if let Some(found) = found.filter(|found| found != SCHEMA_VERSION) {
            return Err(Error::Schema(format!(
                "the database has schema {found}, this indexer {SCHEMA_VERSION}: rebuild it from the chain"
            )));
        }
        db.pragma_update(None, "journal_mode", "WAL")?;
        db.pragma_update(None, "synchronous", "NORMAL")?;
        db.execute_batch(SCHEMA)?;
        RUST_SCHEMA.iter().try_for_each(|schema| db.execute_batch(schema))?;
        Ok(Store { db })
    }

    /// A meta value.
    pub fn meta(&self, key: &str) -> Result<Option<String>> {
        Ok(self
            .db
            .query_row("SELECT value FROM meta WHERE key = ?1", [key], |row| row.get(0))
            .optional()?)
    }

    fn set_meta(db: &Connection, key: &str, value: &str) -> Result<()> {
        db.execute(
            "INSERT INTO meta (key, value) VALUES (?1, ?2) ON CONFLICT (key) DO UPDATE SET value = excluded.value",
            [key, value],
        )?;
        Ok(())
    }

    /// Takes `config` for a new database; refuses a database built for another deployment, start block or chain.
    pub fn configure(&mut self, config: &Config) -> Result<()> {
        let expected = config.meta();
        if self.meta("deployment")?.is_none() {
            if self.tip()?.is_some() {
                return Err(Error::Config("the database holds blocks but no configuration".into()));
            }
            let tx = self.db.transaction()?;
            Self::set_meta(&tx, "schema", SCHEMA_VERSION)?;
            for (key, value) in &expected {
                Self::set_meta(&tx, key, value)?;
            }
            Self::set_meta(&tx, "started_at", &now_iso())?;
            tx.commit()?;
            return Ok(());
        }
        let schema = self.meta("schema")?.unwrap_or_default();
        if schema != SCHEMA_VERSION {
            return Err(Error::Schema(format!(
                "the database has schema {schema}, this indexer {SCHEMA_VERSION}: rebuild it"
            )));
        }
        for (key, what) in [
            (
                "deployment",
                "another deployment (the addresses of the deployment file differ)",
            ),
            ("from_block", "another start block"),
            ("chain_id", "another chain"),
        ] {
            let wanted = expected.iter().find(|(k, _)| *k == key).map(|(_, v)| v.as_str());
            if self.meta(key)?.as_deref() != wanted {
                return Err(Error::Config(format!("the database was built for {what}: rebuild it")));
            }
        }
        Ok(())
    }

    /// The highest stored block.
    pub fn tip(&self) -> Result<Option<Header>> {
        self.header(&format!("{HEADER} ORDER BY number DESC LIMIT 1"), [])
    }

    /// The lowest block of the kept history.
    pub fn lowest(&self) -> Result<Option<Header>> {
        self.header(&format!("{HEADER} ORDER BY number LIMIT 1"), [])
    }

    pub fn block(&self, number: i64) -> Result<Option<Header>> {
        self.header(&format!("{HEADER} WHERE number = ?1"), [number])
    }

    fn header<P: rusqlite::Params>(&self, sql: &str, params: P) -> Result<Option<Header>> {
        Ok(self.db.prepare_cached(sql)?.query_row(params, header).optional()?)
    }

    /// The reason of a halt, kept until the database is rebuilt; None when the indexer is not halted.
    pub fn halted(&self) -> Result<Option<String>> {
        self.meta("halted")
    }

    pub fn set_halted(&self, reason: &str) -> Result<()> {
        Self::set_meta(&self.db, "halted", reason)
    }

    /// The highest block checked against the node after it was applied; -1 when none is.
    pub fn checked(&self) -> Result<i64> {
        Ok(self.meta("checked")?.and_then(|n| n.parse().ok()).unwrap_or(-1))
    }

    pub fn set_checked(&self, number: i64) -> Result<()> {
        Self::set_meta(&self.db, "checked", &number.to_string())
    }

    /// Applies a block and its events, in block order, in one transaction. A halt leaves the tables as they were.
    pub fn apply(&mut self, block: &Header, events: &[Applied]) -> Result<()> {
        let tx = self.db.transaction()?;
        let at = number(block.number);
        for Applied { raw, event } in events {
            let position = params![at, number(raw.transaction_index), number(raw.event_index)];
            let known = tx
                .prepare_cached("SELECT 1 FROM events WHERE block = ?1 AND tx = ?2 AND idx = ?3")?
                .query_row(position, |_| Ok(()))
                .optional()?;
            if known.is_some() {
                continue; // idempotence: this event is already in
            }
            let felts = |list: &[String]| {
                Value::from(
                    list.iter()
                        .map(|felt| canonical(felt).unwrap_or_else(|| felt.clone()))
                        .collect::<Vec<_>>(),
                )
                .to_string()
            };
            tx.prepare_cached(
                "INSERT INTO events (block, tx, idx, source, name, keys, data) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            )?
            .execute(params![
                at,
                number(raw.transaction_index),
                number(raw.event_index),
                raw.source.name(),
                event.name(),
                felts(&raw.keys),
                felts(&raw.data),
            ])?;
            crate::apply::event(&tx, block, raw, *event)?;
        }
        // Sold and PackBought share a transaction (Account.buy_pack), so a Sold of this block without its PackBought is a
        // sale the contract does not make.
        if let Some((t, i)) = crate::apply::unpaired_sale(&tx, at)? {
            return Err(Error::Halt(format!(
                "Sold in block {at} (transaction {t}, event {i}) has no PackBought in its transaction"
            )));
        }
        let stored = tx
            .query_row(&format!("{HEADER} WHERE number = ?1"), [at], header)
            .optional()?;
        if let Some(stored) = stored {
            // Applied before: the same block again changes nothing; another block at that height is not the chain's.
            if !stored.same_block(block) {
                return Err(Error::Halt(format!(
                    "block {} is already stored with another hash",
                    block.number
                )));
            }
            tx.commit()?;
            return Ok(());
        }
        let previous = tx
            .query_row(&format!("{HEADER} ORDER BY number DESC LIMIT 1"), [], header)
            .optional()?;
        if let Some(previous) = previous.filter(|p| p.number < block.number)
            && previous.timestamp / DAY_SECONDS < block.timestamp / DAY_SECONDS
        {
            // The block closes the days that ended since its predecessor: their podium is taken now, from the games
            // over before it. A rewind below it forgets it; applying the block again takes it again.
            let (prev, time) = (number(previous.timestamp), number(block.timestamp));
            tx.execute(
                "INSERT OR IGNORE INTO day_closes (block, prev_time, time) VALUES (?1, ?2, ?3)",
                params![at, prev, time],
            )?;
            tx.prepare_cached(PODIUM)?
                .execute(rusqlite::named_params! { ":prev": prev, ":time": time, ":block": at })?;
        }
        tx.execute(
            "INSERT INTO blocks (number, hash, parent, commitments, timestamp) VALUES (?1, ?2, ?3, ?4, ?5)",
            params![at, block.hash, block.parent, block.commitments, number(block.timestamp)],
        )?;
        tx.commit()?;
        Ok(())
    }

    /// Every table back to block `to` (its state after `to`), in one transaction.
    pub fn rewind(&mut self, to: i64) -> Result<()> {
        let tx = self.db.transaction()?;
        for sql in REWIND {
            tx.prepare_cached(sql)?.execute([to])?;
        }
        crate::ranking::rewind(&tx, to)?;
        let checked: i64 = tx
            .query_row("SELECT value FROM meta WHERE key = 'checked'", [], |row| {
                row.get::<_, String>(0)
            })
            .optional()?
            .and_then(|n| n.parse().ok())
            .unwrap_or(-1);
        if checked > to {
            Self::set_meta(&tx, "checked", &to.to_string())?;
        }
        tx.commit()?;
        Ok(())
    }

    /// Forgets the block headers below `floor`: the rows are the state and stay, but for the Puzzle's days ended by the
    /// time of block `floor`, which keep their final ranking only (`puzzle::prune`, from the rows at or below `floor`), and
    /// the Joust's guild weeks settled at or below `floor`, which keep their final standing only (`joust::prune`), and
    /// the Expedition's weeks over at `floor`, which keep each board's final result only (`expedition::prune`), the
    /// Masterpiece's, which keep each board's last open and move (`masterpiece::prune`), and the Colossus's, which keep
    /// each builder's and each board's totals (`colossus::prune`).
    pub fn prune(&mut self, floor: i64) -> Result<()> {
        let sql = "SELECT timestamp FROM blocks WHERE number = ?1";
        if let Some(time) = self.db.query_row(sql, [floor], |r| r.get::<_, i64>(0)).optional()? {
            crate::puzzle::prune(&self.db, time / crate::puzzle::DAY, floor)?;
        }
        crate::joust::prune(&self.db, floor)?;
        crate::expedition::prune(&self.db, floor)?;
        crate::masterpiece::prune(&self.db, floor)?;
        crate::colossus::prune(&self.db, floor)?;
        self.db.execute("DELETE FROM blocks WHERE number < ?1", [floor])?;
        Ok(())
    }

    /// Every row of every table of `TABLES` and `RUST_TABLES`, in a fixed order, as JSON (INTEGER a number, TEXT a string, NULL null):
    /// two databases hold the same tables when their dumps are equal.
    pub fn dump(&self) -> Result<Map<String, Value>> {
        let mut tables = Map::new();
        for (table, order) in TABLES.iter().chain(RUST_TABLES) {
            let mut statement = self.db.prepare(&format!("SELECT * FROM {table} ORDER BY {order}"))?;
            let columns: Vec<String> = statement.column_names().map(str::to_owned).collect();
            let rows = statement
                .query_map([], |row| {
                    let mut object = Map::new();
                    for (index, column) in columns.iter().enumerate() {
                        let value = match row.get_ref(index)? {
                            ValueRef::Null => Value::Null,
                            ValueRef::Integer(n) => n.into(),
                            ValueRef::Real(x) => x.into(),
                            ValueRef::Text(text) => String::from_utf8_lossy(text).into_owned().into(),
                            ValueRef::Blob(blob) => blob.to_vec().into(),
                        };
                        object.insert(column.clone(), value);
                    }
                    Ok(Value::Object(object))
                })?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            tables.insert((*table).to_owned(), rows.into());
        }
        Ok(tables)
    }
}

/// The wall-clock time, ISO 8601 in UTC to the second (the `started_at` meta row).
fn now_iso() -> String {
    let seconds = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_secs());
    let (days, rest) = (seconds / DAY_SECONDS, seconds % DAY_SECONDS);
    // Days since 1970-01-01 to a civil date (Howard Hinnant's algorithm), for days on or after the epoch.
    let z = days + 719_468;
    let era = z / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + u64::from(month <= 2);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z",
        rest / 3600,
        rest % 3600 / 60,
        rest % 60
    )
}
