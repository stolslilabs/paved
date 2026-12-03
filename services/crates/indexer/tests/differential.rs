//! The differential test of the two indexers (#1225): each scenario of `tests/differential/` is a scripted chain,
//! replayed here through this indexer and the fake node of #1223; the status and the reason of a halt, the served block
//! and the dump of every table must equal the scenario's `.dump.json`, which `@paved/indexer` writes and checks against itself
//! (`packages/indexer/src/differential.test.ts`). The replay is `common/mod.rs`'s.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::path::{Path, PathBuf};

use paved_indexer::follow::Indexer;
use paved_indexer::store::{Store, TABLES};
use serde_json::Value;

fn dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/differential")
}

fn scenarios() -> Vec<PathBuf> {
    let mut files: Vec<PathBuf> = std::fs::read_dir(dir())
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .filter(|path| {
            let name = path.file_name().unwrap().to_str().unwrap();
            name.ends_with(".json") && !name.ends_with(".dump.json")
        })
        .collect();
    files.sort();
    files
}

#[tokio::test]
async fn every_scenario_gives_the_typescript_indexers_tables() {
    let files = scenarios();
    assert!(!files.is_empty(), "no scenario in {}", dir().display());
    for file in files {
        let scenario: Value = serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
        let expected: Value =
            serde_json::from_str(&std::fs::read_to_string(file.with_extension("dump.json")).unwrap()).unwrap();
        let name = file.file_name().unwrap().to_string_lossy().into_owned();
        same(&name, &scenario, &expected).await;
    }
}

/// The scenarios recorded from the TypeScript tests (`packages/indexer/src/testing/record.ts`): a file per test file, its
/// scenarios one per line, and its dump the outcome of each.
#[tokio::test]
async fn every_recorded_scenario_gives_the_typescript_indexers_tables() {
    let recorded = dir().join("recorded");
    let mut files: Vec<PathBuf> = std::fs::read_dir(&recorded)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .filter(|path| {
            let name = path.file_name().unwrap().to_str().unwrap();
            name.ends_with(".json") && !name.ends_with(".dump.json")
        })
        .collect();
    files.sort();
    assert!(!files.is_empty(), "no recorded scenario in {}", recorded.display());
    for file in files {
        let scenarios: Vec<Value> = serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
        let expected: Vec<Value> =
            serde_json::from_str(&std::fs::read_to_string(file.with_extension("dump.json")).unwrap()).unwrap();
        assert_eq!(
            scenarios.len(),
            expected.len(),
            "{}: one outcome per scenario",
            file.display()
        );
        for (scenario, expected) in scenarios.iter().zip(&expected) {
            let name = format!(
                "{} ({})",
                file.file_name().unwrap().to_string_lossy(),
                scenario["tests"]
            );
            same(&name, scenario, expected).await;
        }
    }
}

/// Replays `scenario` and compares its outcome with the TypeScript indexer's (`expected`).
async fn same(name: &str, scenario: &Value, expected: &Value) {
    let (indexer, _node, late) = common::replay_counted(scenario, ":memory:").await;
    // Every change a test made while the indexer read is made while this one reads.
    assert_eq!(late, 0, "{name}: a change of the chain no read reached");
    let outcome = serde_json::json!({
        "status": indexer.status.name(),
        "reason": indexer.reason,
        "served": indexer.served.as_ref().map(|served| served.number),
        "tables": indexer.store().dump().unwrap(),
    });
    // A recorded scenario's dump holds the rewinds too (a reorg in flight rewinds as the TypeScript indexer does).
    if !expected["rewinds"].is_null() {
        assert_eq!(
            indexer.rewind_count,
            expected["rewinds"].as_u64().unwrap(),
            "{name}: the rewinds"
        );
    }
    assert_eq!(
        outcome["status"], expected["status"],
        "{name}: the status ({})",
        outcome["reason"]
    );
    // The reason of a halt is the TypeScript indexer's word for word, but an undecodable event's: the payload check
    // gives the same verdicts (tests/decode.rs) in its own words.
    let undecodable = |value: &Value| value.as_str().is_some_and(|r| r.starts_with("undecodable event"));
    if !undecodable(&expected["reason"]) || !undecodable(&outcome["reason"]) {
        assert_eq!(outcome["reason"], expected["reason"], "{name}: the reason");
    }
    assert_eq!(outcome["served"], expected["served"], "{name}: the served block");
    // Every table of the TypeScript dump is one of this store's, and the reverse.
    let mut theirs: Vec<&String> = expected["tables"].as_object().unwrap().keys().collect();
    let mut ours: Vec<&str> = TABLES.iter().map(|(table, _)| *table).collect();
    theirs.sort();
    ours.sort_unstable();
    assert_eq!(theirs, ours, "{name}: the tables");
    for (table, _) in TABLES {
        assert_eq!(
            outcome["tables"][table], expected["tables"][table],
            "{name}: the table {table}"
        );
    }
}

/// The schema is the TypeScript store's, table for table and column for column (comments and spaces aside).
#[test]
fn the_schema_is_the_typescript_stores() {
    let normal = |sql: &str| -> String {
        sql.lines()
            .map(|line| line.split("--").next().unwrap_or_default())
            .collect::<Vec<_>>()
            .join(" ")
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
    };
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
    let typescript = std::fs::read_to_string(root.join("packages/indexer/src/store.ts")).unwrap();
    let start = typescript.find("const SCHEMA = `").unwrap() + "const SCHEMA = `".len();
    let end = start + typescript[start..].find('`').unwrap();
    let rust = std::fs::read_to_string(Path::new(env!("CARGO_MANIFEST_DIR")).join("src/schema.sql")).unwrap();
    assert_eq!(normal(&rust), normal(&typescript[start..end]));
}

/// A database file of the temporary folder, removed with its WAL files before and after.
struct TempDb(String);

impl TempDb {
    fn new(name: &str) -> TempDb {
        let path = std::env::temp_dir().join(format!("paved-differential-{}-{name}.sqlite", std::process::id()));
        let db = TempDb(path.to_string_lossy().into_owned());
        db.remove();
        db
    }

    fn remove(&self) {
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(format!("{}{suffix}", self.0));
        }
    }
}

impl Drop for TempDb {
    fn drop(&mut self) {
        self.remove();
    }
}

fn scenario(file: &str) -> Value {
    serde_json::from_str(&std::fs::read_to_string(dir().join(file)).unwrap()).unwrap()
}

/// The scenario's indexer on its database file again, after a restart (`rebuild`: from an empty database).
fn restarted(scenario: &Value, node: &paved_chain::fake::FakeNode, db: &TempDb, rebuild: bool) -> Indexer {
    let store = Store::open(&db.0, rebuild).unwrap();
    Indexer::new(
        common::chain(node, scenario),
        store,
        &common::config(scenario),
        common::options(scenario),
    )
    .unwrap()
}

/// `rebuild` over the final chain gives the database of the first run, whose reorganisations and catch-up by range it
/// never saw: every read table included.
#[tokio::test]
async fn a_rebuild_gives_the_first_runs_tables() {
    for file in ["families.json", "families-twice.json", "player.json"] {
        let scenario = scenario(file);
        let db = TempDb::new(file);
        let (first, node) = common::replay(&scenario, &db.0).await;
        assert_eq!(first.status.name(), "ok", "{file}: {}", first.reason);
        let tables = first.store().dump().unwrap();
        drop(first);
        let mut rebuilt = restarted(&scenario, &node, &db, true);
        assert!(rebuilt.store().tip().unwrap().is_none(), "{file}: rebuild starts empty");
        rebuilt.settle().await.unwrap();
        assert_eq!(rebuilt.store().dump().unwrap(), tables, "{file}");
    }
}

/// A contradiction of the read tables halts again after a restart, for the same reason, the tables as they were.
#[tokio::test]
async fn a_contradictions_halt_survives_a_restart() {
    for file in [
        "halt-pack-balance.json",
        "halt-settled-score.json",
        "halt-skins-not-owned.json",
    ] {
        let scenario = scenario(file);
        let db = TempDb::new(file);
        let (first, node) = common::replay(&scenario, &db.0).await;
        assert_eq!(first.status.name(), "halted", "{file}");
        let (reason, tables) = (first.reason.clone(), first.store().dump().unwrap());
        drop(first);
        let mut again = restarted(&scenario, &node, &db, false);
        again.settle().await.unwrap();
        assert_eq!(again.status.name(), "halted", "{file}");
        assert_eq!(again.reason, reason, "{file}");
        assert_eq!(
            again.store().dump().unwrap(),
            tables,
            "{file}: a halted block is never applied"
        );
    }
}
