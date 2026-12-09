//! The reads of the read API (`api`), ported from `@paved/indexer`'s `queries.ts`: every one is made as of a served
//! block (`head`), so the follow loop may apply the next blocks meanwhile.

use std::collections::HashSet;

use rusqlite::{Connection, OptionalExtension};
use serde_json::Value;

use crate::api::Failure;

/// A meta value.
pub fn meta(db: &Connection, key: &str) -> Result<Option<String>, Failure> {
    Ok(db
        .prepare_cached("SELECT value FROM meta WHERE key = ?1")?
        .query_row([key], |row| row.get(0))
        .optional()?)
}

/// Whether a definition's tasks (`[{taskId, total}]`) are served: at least one, each with a total, no id twice
/// (`quests.ts`'s `consistent`).
pub(crate) fn consistent(tasks: &str) -> Result<bool, Failure> {
    let tasks: Value = serde_json::from_str(tasks)?;
    let tasks = tasks.as_array().map(Vec::as_slice).unwrap_or_default();
    let mut ids = HashSet::new();
    Ok(!tasks.is_empty()
        && tasks.iter().all(|task| {
            task["total"].as_f64().is_some_and(|total| total > 0.0) && ids.insert(task["taskId"].to_string())
        }))
}

/// How many quest and achievement definitions at `head` are excluded as inconsistent (`checks.definitions_excluded`).
pub fn excluded_definitions(db: &Connection, head: u64) -> Result<u64, Failure> {
    let head = i64::try_from(head).unwrap_or(i64::MAX);
    let mut statement = db.prepare_cached(
        "SELECT tasks FROM quests WHERE def_block <= ?1 UNION ALL SELECT tasks FROM achievements WHERE def_block <= ?1",
    )?;
    let mut excluded = 0;
    for tasks in statement.query_map([head], |row| row.get::<_, String>(0))? {
        if !consistent(&tasks?)? {
            excluded += 1;
        }
    }
    Ok(excluded)
}

#[cfg(test)]
mod tests {
    use super::consistent;

    #[test]
    fn a_definition_is_consistent_with_tasks_each_with_a_total_and_no_id_twice() {
        let is = |tasks| consistent(tasks).unwrap();
        assert!(is(r#"[{"taskId":1,"total":5},{"taskId":2,"total":7}]"#));
        assert!(!is("[]"));
        assert!(!is(r#"[{"taskId":1,"total":0}]"#));
        assert!(!is(r#"[{"taskId":1,"total":5},{"taskId":1,"total":7}]"#));
    }
}
