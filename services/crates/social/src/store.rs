//! The social service's database (`services.md` 7): its own SQLite file, never the indexer's, in WAL mode. Its data
//! cannot be rebuilt from the chain, so its schema moves by numbered migrations applied at start, never by a drop. One
//! writer connection; the reads take a connection of a small pool.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicU64;
use std::sync::{Mutex, MutexGuard, PoisonError, RwLock};
use std::time::Duration;

use paved_protocol::Felt;
use rusqlite::{Connection, OpenFlags, OptionalExtension, TransactionBehavior, params};
use sha2::{Digest, Sha256};

/// The migrations, in order: migration `n` (from 1) takes the file from version `n - 1` to `n` (`PRAGMA user_version`).
/// A migration is never edited once merged; a change is a new one.
pub const MIGRATIONS: &[&str] = &[
    include_str!("migrations/0001_sessions.sql"),
    include_str!("migrations/0002_challenges.sql"),
    include_str!("migrations/0003_world.sql"),
    include_str!("migrations/0004_reports.sql"),
    include_str!("migrations/0005_follows.sql"),
    include_str!("migrations/0006_presence.sql"),
    include_str!("migrations/0007_events.sql"),
    include_str!("migrations/0008_mutes.sql"),
    include_str!("migrations/0009_facts.sql"),
    include_str!("migrations/0010_reads.sql"),
    include_str!("migrations/0011_keys.sql"),
    include_str!("migrations/0012_envelopes.sql"),
    include_str!("migrations/0013_sides.sql"),
    include_str!("migrations/0014_epochs.sql"),
    include_str!("migrations/0015_epoch_requests.sql"),
    include_str!("migrations/0016_guild_requests.sql"),
    include_str!("migrations/0017_guild_news.sql"),
    include_str!("migrations/0018_moderation.sql"),
    include_str!("migrations/0019_deleted.sql"),
];

/// The version a file has once every migration is applied.
pub const VERSION: u32 = MIGRATIONS.len() as u32;

/// `PRAGMA application_id` of the social service's file ("PVSS"): a file of another program (the indexer's) is refused.
pub const APPLICATION_ID: i32 = 0x5056_5353;

/// The idle read connections kept.
const READERS: usize = 4;

/// How long a statement waits for the writer's lock before it fails.
const BUSY: Duration = Duration::from_secs(5);

#[derive(Debug)]
pub enum Error {
    Sqlite(rusqlite::Error),
    /// The file is not the social service's, or is newer than this build.
    Refused(String),
    /// A connection's lock was poisoned by a panic.
    Poisoned,
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Error::Sqlite(e) => write!(f, "database: {e}"),
            Error::Refused(why) => write!(f, "database refused: {why}"),
            Error::Poisoned => f.write_str("database: a connection's lock is poisoned"),
        }
    }
}

impl std::error::Error for Error {}

impl From<rusqlite::Error> for Error {
    fn from(e: rusqlite::Error) -> Self {
        Error::Sqlite(e)
    }
}

pub type Result<T> = std::result::Result<T, Error>;

/// Applies the migrations after the file's version up to `target`, in one transaction. A file of another application, or
/// of a version past `target`, is refused before anything is written.
pub fn migrate(db: &mut Connection, target: u32) -> Result<()> {
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let id: i32 = tx.pragma_query_value(None, "application_id", |row| row.get(0))?;
    let version: u32 = tx.pragma_query_value(None, "user_version", |row| row.get(0))?;
    let tables: u32 = tx.query_row("SELECT count(*) FROM sqlite_master", [], |row| row.get(0))?;
    if id != APPLICATION_ID && (id != 0 || tables > 0) {
        return Err(Error::Refused(format!(
            "application id {id:#x}, not the social service's: is it another service's file?"
        )));
    }
    if version > target {
        return Err(Error::Refused(format!(
            "the file is at version {version}, this build knows {target}: run the newer build"
        )));
    }
    for (n, sql) in MIGRATIONS
        .iter()
        .enumerate()
        .take(target as usize)
        .skip(version as usize)
    {
        tx.execute_batch(sql)?;
        tracing::info!(version = n + 1, "database migrated");
    }
    tx.pragma_update(None, "application_id", APPLICATION_ID)?;
    tx.pragma_update(None, "user_version", target)?;
    tx.commit()?;
    Ok(())
}

/// The SHA-256 of a token: what the database keeps of it.
pub fn token_hash(token: &str) -> [u8; 32] {
    Sha256::digest(token.as_bytes()).into()
}

/// A felt as the database keeps it: `0x` and 64 hex digits.
pub fn hex(felt: Felt) -> String {
    felt.to_fixed_hex_string()
}

pub fn felt(text: String) -> rusqlite::Result<Felt> {
    Felt::from_hex(&text)
        .map_err(|e| rusqlite::Error::FromSqlConversionFailure(0, rusqlite::types::Type::Text, e.to_string().into()))
}

/// A time (seconds) as SQLite's integer.
pub fn sql(time: u64) -> i64 {
    i64::try_from(time).unwrap_or(i64::MAX)
}

/// A stored time.
pub fn time(value: i64) -> u64 {
    u64::try_from(value).unwrap_or(0)
}

/// A session as it is stored.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Session {
    pub account: Felt,
    pub public_key: Felt,
    pub created_at: u64,
    pub expires_at: u64,
}

pub struct Store {
    path: PathBuf,
    writer: Mutex<Connection>,
    readers: Mutex<Vec<Connection>>,
    /// Counts the blocks and unblocks written, so that an open socket knows to read its player's again.
    pub(crate) blocks_changed: AtomicU64,
    /// Counts each player's writes of their mutes and read marks, by player, so that their open sockets read them again
    /// (one player's, not every socket's as for a block: a read mark is frequent).
    marks: RwLock<HashMap<String, u64>>,
}

fn lock<T>(mutex: &Mutex<T>) -> Result<MutexGuard<'_, T>> {
    mutex.lock().map_err(|_| Error::Poisoned)
}

impl Store {
    /// Opens (or creates) the file at `path` and brings it to `VERSION`.
    pub fn open(path: impl AsRef<Path>) -> Result<Store> {
        let path = path.as_ref().to_path_buf();
        let mut db = Connection::open(&path)?;
        db.busy_timeout(BUSY)?;
        // The checks first: a file refused is left as it was (WAL is a setting the file keeps).
        migrate(&mut db, VERSION)?;
        db.pragma_update(None, "journal_mode", "WAL")?;
        db.pragma_update(None, "synchronous", "NORMAL")?;
        db.pragma_update(None, "foreign_keys", true)?;
        Ok(Store {
            path,
            writer: Mutex::new(db),
            readers: Mutex::new(Vec::new()),
            blocks_changed: AtomicU64::new(0),
            marks: RwLock::default(),
        })
    }

    /// Runs `f` on the writer.
    pub fn write<T>(&self, f: impl FnOnce(&mut Connection) -> Result<T>) -> Result<T> {
        f(&mut *lock(&self.writer)?)
    }

    /// Counts a write of `player`'s mutes or read marks; call it under the writer, as a block's count.
    pub(crate) fn marked(&self, player: &str) {
        let mut marks = self.marks.write().unwrap_or_else(PoisonError::into_inner);
        *marks.entry(player.to_owned()).or_default() += 1;
    }

    /// The writes of `player`'s mutes and read marks counted so far.
    pub(crate) fn marks_of(&self, player: &str) -> u64 {
        let marks = self.marks.read().unwrap_or_else(PoisonError::into_inner);
        marks.get(player).copied().unwrap_or(0)
    }

    /// Runs `f` on a read-only connection of the pool (opened when none is idle).
    pub fn read<T>(&self, f: impl FnOnce(&Connection) -> Result<T>) -> Result<T> {
        let idle = lock(&self.readers)?.pop();
        let db = match idle {
            Some(db) => db,
            None => {
                let db = Connection::open_with_flags(
                    &self.path,
                    OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX | OpenFlags::SQLITE_OPEN_URI,
                )?;
                db.busy_timeout(BUSY)?;
                db
            }
        };
        let out = f(&db);
        let mut readers = lock(&self.readers)?;
        if readers.len() < READERS {
            readers.push(db);
        }
        out
    }

    /// Stores a new session of `account` with the key its login checked, ending at `expires_at`, and drops the sessions
    /// already expired at `now`; the account joins the players the service knows. The token is the caller's (random);
    /// only its hash is kept. Whether it is stored: an account banned at `now` gets none (`moderation`).
    pub fn create_session(
        &self,
        token: &str,
        account: Felt,
        public_key: Felt,
        now: u64,
        expires_at: u64,
    ) -> Result<bool> {
        self.write(|db| {
            let tx = db.transaction()?;
            if crate::moderation::sanction(&tx, &hex(account), crate::moderation::BAN, now)?.is_some() {
                return Ok(false);
            }
            tx.execute("DELETE FROM sessions WHERE expires_at <= ?1", [sql(now)])?;
            tx.execute(
                "INSERT INTO sessions (token_hash, account, public_key, created_at, expires_at) VALUES (?1, ?2, ?3, ?4, ?5)",
                params![token_hash(token), hex(account), hex(public_key), sql(now), sql(expires_at)],
            )?;
            let player = "INSERT OR IGNORE INTO players (account, since) VALUES (?1, ?2)";
            tx.execute(player, params![hex(account), sql(now)])?;
            tx.commit()?;
            Ok(true)
        })
    }

    /// The session of `token` still open at `now`.
    pub fn session(&self, token: &str, now: u64) -> Result<Option<Session>> {
        self.read(|db| {
            let row = db
                .query_row(
                    "SELECT account, public_key, created_at, expires_at FROM sessions \
                     WHERE token_hash = ?1 AND expires_at > ?2",
                    params![token_hash(token), sql(now)],
                    |row| {
                        Ok(Session {
                            account: felt(row.get(0)?)?,
                            public_key: felt(row.get(1)?)?,
                            created_at: time(row.get(2)?),
                            expires_at: time(row.get(3)?),
                        })
                    },
                )
                .optional()?;
            Ok(row)
        })
    }

    /// Moves the end of `token`'s session to `expires_at` (a renewal), if it is still open at `now`.
    pub fn renew_session(&self, token: &str, now: u64, expires_at: u64) -> Result<()> {
        self.write(|db| {
            db.execute(
                "UPDATE sessions SET expires_at = ?3 WHERE token_hash = ?1 AND expires_at > ?2",
                params![token_hash(token), sql(now), sql(expires_at)],
            )?;
            Ok(())
        })
    }

    /// Ends every session of `account` (its key rotated); how many there were.
    pub fn end_sessions_of(&self, account: Felt) -> Result<usize> {
        self.write(|db| Ok(db.execute("DELETE FROM sessions WHERE account = ?1", [hex(account)])?))
    }

    /// Stores a challenge given at `now`, and drops the challenges expired by then.
    pub fn create_challenge(&self, nonce: Felt, origin: &str, now: u64, expires_at: u64) -> Result<()> {
        self.write(|db| {
            let tx = db.transaction()?;
            tx.execute("DELETE FROM challenges WHERE expires_at <= ?1", [sql(now)])?;
            tx.execute(
                "INSERT INTO challenges (nonce, origin, expires_at) VALUES (?1, ?2, ?3)",
                params![hex(nonce), origin, sql(expires_at)],
            )?;
            tx.commit()?;
            Ok(())
        })
    }

    /// Takes the challenge given with exactly these `nonce`, `origin` and expiry, still open at `now`: whether there was
    /// one. A challenge is taken once.
    pub fn take_challenge(&self, nonce: Felt, origin: &str, expires_at: u64, now: u64) -> Result<bool> {
        self.write(|db| {
            let taken = db.execute(
                "DELETE FROM challenges WHERE nonce = ?1 AND origin = ?2 AND expires_at = ?3 AND expires_at > ?4",
                params![hex(nonce), origin, sql(expires_at), sql(now)],
            )?;
            Ok(taken > 0)
        })
    }

    /// Ends `token`'s session; whether there was one.
    pub fn end_session(&self, token: &str) -> Result<bool> {
        self.write(|db| Ok(db.execute("DELETE FROM sessions WHERE token_hash = ?1", [token_hash(token)])? > 0))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A fresh file in the system's temporary folder, removed with its WAL files when dropped.
    struct TempFile(PathBuf);

    impl TempFile {
        pub fn new(name: &str) -> TempFile {
            use std::sync::atomic::{AtomicU32, Ordering};
            static N: AtomicU32 = AtomicU32::new(0);
            let n = N.fetch_add(1, Ordering::Relaxed);
            let path = std::env::temp_dir().join(format!("paved-social-{}-{name}-{n}.sqlite", std::process::id()));
            let file = TempFile(path);
            file.remove();
            file
        }

        fn remove(&self) {
            for suffix in ["", "-wal", "-shm"] {
                let _ = std::fs::remove_file(format!("{}{suffix}", self.0.display()));
            }
        }
    }

    impl Drop for TempFile {
        fn drop(&mut self) {
            self.remove();
        }
    }

    fn version(path: &Path) -> u32 {
        let db = Connection::open(path).unwrap();
        db.pragma_query_value(None, "user_version", |row| row.get(0)).unwrap()
    }

    #[test]
    fn every_earlier_version_migrates_to_the_latest() {
        for from in 0..=VERSION {
            let file = TempFile::new("migrate");
            let mut db = Connection::open(&file.0).unwrap();
            migrate(&mut db, from).unwrap();
            // A session from before the follows (versions 1 to 4): its account is a player once migrated.
            let s1 = (1..5).contains(&from);
            if s1 {
                db.execute("INSERT INTO sessions VALUES (x'00', '0xa', '0x1', 5, 50)", [])
                    .unwrap();
            }
            drop(db);
            assert_eq!(version(&file.0), from);
            let store = Store::open(&file.0).unwrap();
            assert_eq!(version(&file.0), VERSION, "from {from}");
            let players = "SELECT count(*) FROM players WHERE account = '0xa'";
            let known: u32 = store.read(|db| Ok(db.query_row(players, [], |r| r.get(0))?)).unwrap();
            assert_eq!(known, u32::from(s1), "from {from}");
            store.create_session("t", Felt::ONE, Felt::TWO, 10, 20).unwrap();
            assert!(store.session("t", 10).unwrap().is_some());
            store.create_challenge(Felt::ONE, "o", 10, 20).unwrap();
            assert!(store.take_challenge(Felt::ONE, "o", 20, 10).unwrap());
        }
    }

    #[test]
    fn a_follow_signed_ahead_before_migration_8_is_not_new_once_seen() {
        let file = TempFile::new("stored-at");
        let mut db = Connection::open(&file.0).unwrap();
        migrate(&mut db, 7).unwrap();
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs();
        let (a, b) = (Felt::from(0xau32), Felt::from(0xbu32));
        let (ha, hb) = (hex(a), hex(b));
        let follow = format!(
            "INSERT INTO players (account, since) VALUES ('{ha}', 0), ('{hb}', 0); \
             INSERT INTO follows VALUES ('{hb}', '{ha}', {}, '0x1', '0x2')",
            now + 60
        );
        db.execute_batch(&follow).unwrap();
        drop(db);
        let store = Store::open(&file.0).unwrap();
        let new = |store: &Store| {
            store.lists(a, now).unwrap()[2]
                .iter()
                .map(|r| r.is_new)
                .collect::<Vec<_>>()
        };
        assert_eq!(new(&store), [true]);
        // Seen by the service's clock after the migration stored the follow (by SQLite's `now`, which a second
        // boundary may have put past `now` above under load): a second read after `Store::open`.
        let seen = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs();
        store.see_followers(a, seen).unwrap();
        assert_eq!(new(&store), [false]);
    }

    #[test]
    fn the_private_messages_kept_before_migration_13_accept_their_authors_side() {
        let file = TempFile::new("sides");
        let mut db = Connection::open(&file.0).unwrap();
        migrate(&mut db, 12).unwrap();
        let envelope =
            "INSERT INTO envelopes (conversation, author, at, counter, envelope) VALUES (?1, ?2, 0, ?3, '{}')";
        for (conversation, author, counter) in [
            ("dm:a:b", "0xa", 1),
            ("dm:a:b", "0xb", 1),
            ("dm:a:b", "0xa", 2),
            ("dm:a:c", "0xc", 1),
        ] {
            db.execute(envelope, params![conversation, author, counter]).unwrap();
        }
        drop(db);
        let store = Store::open(&file.0).unwrap();
        let sides = "SELECT player, conversation, accepted, declined FROM sides ORDER BY conversation, player";
        let rows: Vec<(String, String, bool, bool)> = store
            .read(|db| {
                let mut query = db.prepare(sides)?;
                let rows = query.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?;
                Ok(rows.collect::<rusqlite::Result<_>>()?)
            })
            .unwrap();
        let side = |p: &str, c: &str| (p.to_owned(), c.to_owned(), true, false);
        // Both wrote in a:b, so it is open for both; c's message to a still waits as a's request.
        assert_eq!(
            rows,
            [side("0xa", "dm:a:b"), side("0xb", "dm:a:b"), side("0xc", "dm:a:c")]
        );
    }

    #[test]
    fn a_newer_or_foreign_file_is_refused_untouched() {
        let newer = TempFile::new("newer");
        Connection::open(&newer.0)
            .unwrap()
            .execute_batch(&format!(
                "PRAGMA application_id = {APPLICATION_ID}; PRAGMA user_version = {};",
                VERSION + 1
            ))
            .unwrap();
        assert!(matches!(Store::open(&newer.0), Err(Error::Refused(_))));
        assert_eq!(version(&newer.0), VERSION + 1);

        // A file of another program: tables, and no (or another) application id, as the indexer's.
        let foreign = TempFile::new("foreign");
        Connection::open(&foreign.0)
            .unwrap()
            .execute_batch("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT)")
            .unwrap();
        assert!(matches!(Store::open(&foreign.0), Err(Error::Refused(_))));
        assert_eq!(version(&foreign.0), 0);
        let mode: String = Connection::open(&foreign.0)
            .unwrap()
            .pragma_query_value(None, "journal_mode", |row| row.get(0))
            .unwrap();
        assert_eq!(mode, "delete", "a refused file keeps its journal mode");
    }

    #[test]
    fn a_session_is_found_by_its_token_until_it_ends_and_survives_a_reopen() {
        let file = TempFile::new("sessions");
        let store = Store::open(&file.0).unwrap();
        let (account, key) = (Felt::from(0xabcu32), Felt::from(0x123u32));
        store.create_session("token-a", account, key, 100, 200).unwrap();
        let session = store.session("token-a", 150).unwrap().unwrap();
        assert_eq!(
            (session.account, session.public_key, session.expires_at),
            (account, key, 200)
        );
        assert!(store.session("token-b", 150).unwrap().is_none());
        assert!(store.session("token-a", 200).unwrap().is_none(), "ended at its expiry");

        store.renew_session("token-a", 150, 300).unwrap();
        drop(store);
        let store = Store::open(&file.0).unwrap();
        assert_eq!(store.session("token-a", 250).unwrap().map(|s| s.expires_at), Some(300));

        // Only the hash is stored.
        let stored: Vec<u8> = store
            .read(|db| Ok(db.query_row("SELECT token_hash FROM sessions", [], |r| r.get(0))?))
            .unwrap();
        assert_eq!(stored, token_hash("token-a"));

        // A new session drops the expired ones.
        store.create_session("token-c", account, key, 400, 500).unwrap();
        let count: u32 = store
            .read(|db| Ok(db.query_row("SELECT count(*) FROM sessions", [], |r| r.get(0))?))
            .unwrap();
        assert_eq!(count, 1);
        assert!(store.end_session("token-c").unwrap());
        store.create_session("token-d", account, key, 400, 500).unwrap();
        store.create_session("token-e", Felt::TWO, key, 400, 500).unwrap();
        assert_eq!(store.end_sessions_of(account).unwrap(), 1);
        assert!(store.session("token-e", 400).unwrap().is_some());
        assert!(!store.end_session("token-c").unwrap());
        assert!(store.session("token-c", 400).unwrap().is_none());
    }
}
