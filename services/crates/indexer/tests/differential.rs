//! The differential test of the two indexers (#1225): each scenario of `tests/differential/` is a scripted chain,
//! replayed here through this indexer and the fake node of #1223; the status, the served block and the dump of the
//! tables this crate fills must equal the scenario's `.dump.json`, which `@paved/indexer` writes and checks against
//! itself (`packages/indexer/src/differential.test.ts`). The replay is `common/mod.rs`'s.
//!
//! `PORTED` grows with each family of tables; the dump's other tables are compared once their family is ported.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use std::path::{Path, PathBuf};

use paved_indexer::store::TABLES;
use serde_json::Value;

/// The tables this crate fills: the block log.
const PORTED: &[&str] = &["blocks", "events", "day_closes"];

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
        let (indexer, _node) = common::replay(&scenario, ":memory:").await;
        let outcome = serde_json::json!({
            "status": indexer.status.name(),
            "served": indexer.served.as_ref().map(|served| served.number),
            "tables": indexer.store().dump().unwrap(),
        });
        let name = file.file_name().unwrap().to_string_lossy();
        assert_eq!(outcome["status"], expected["status"], "{name}: the status");
        assert_eq!(outcome["served"], expected["served"], "{name}: the served block");
        // Every table of the TypeScript dump is one of this store's, and the reverse.
        let mut theirs: Vec<&String> = expected["tables"].as_object().unwrap().keys().collect();
        let mut ours: Vec<&str> = TABLES.iter().map(|(table, _)| *table).collect();
        theirs.sort();
        ours.sort_unstable();
        assert_eq!(theirs, ours, "{name}: the tables");
        for table in PORTED {
            assert_eq!(
                outcome["tables"][table], expected["tables"][table],
                "{name}: the table {table}"
            );
        }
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
