//! The weekly Joust (#1229, part 3): the rules against the contracts' parity fixture (`contracts/fixtures/joust.json`,
//! game-core's: the bands, the rating table, the outcomes, the scores, the pairings), its two whole weeks replayed through
//! the fake node (the indexer halts on any registration, entry, result, settlement or claim the contract's rules would not
//! give), the routes' answers against the fixture and their generated wire types, the store's halts and the decoder's
//! refusals.

#![allow(clippy::expect_used, clippy::unwrap_used)]

mod common;

use paved_chain::events::Indexed;
use paved_indexer::follow::{Indexer, Status};
use paved_indexer::joust::{BYE, Score, band_of, outcome, pairs, rating_change};
use paved_protocol::wire::indexer::{JoustGameAnswer, JoustRankingAnswer, JoustWeekAnswer};
use serde_json::{Value, json};
use starknet_types_core::felt::Felt;
use starknet_types_core::hash::{Poseidon, StarkHash};

/// The fixture's offset of a signed number.
const OFFSET: i64 = 100_000;

fn parity() -> Value {
    serde_json::from_str(include_str!("../../../../contracts/fixtures/joust.json")).unwrap()
}

fn numbers(part: &str) -> Vec<i64> {
    parity()[part]
        .as_array()
        .unwrap()
        .iter()
        .map(|n| n.as_i64().unwrap())
        .collect()
}

fn word(s: i64) -> Felt {
    Poseidon::hash_array(&[Felt::from(s)])
}

#[test]
fn the_bands_the_rating_table_and_the_outcomes_are_the_contracts() {
    for case in numbers("bands").chunks(2) {
        assert_eq!(band_of(case[0] - OFFSET), case[1], "{case:?}");
    }
    for case in numbers("wins").chunks(2) {
        assert_eq!(rating_change(1_000, 1_000 + case[0] - OFFSET, 1), case[1], "{case:?}");
    }
    for case in numbers("elo").chunks(4) {
        assert_eq!(
            rating_change(case[0] - OFFSET, case[1] - OFFSET, case[2]),
            case[3] - OFFSET,
            "{case:?}"
        );
    }
    let score = |s: &[i64]| Score {
        total: s[0],
        eleventh: s[1],
        played: s[2],
    };
    for case in numbers("outcomes").chunks(7) {
        assert_eq!(outcome(score(&case[..3]), score(&case[3..6])), case[6], "{case:?}");
    }
    let all = numbers("scores");
    let (mut at, mut cases) = (0, 0);
    while at < all.len() {
        let games = all[at] as usize;
        let mut bests = std::collections::BTreeMap::new();
        for game in all[at + 1..at + 1 + 2 * games].chunks(2) {
            let best = bests.entry(game[0]).or_insert(game[1]);
            *best = (*best).max(game[1]);
        }
        at += 1 + 2 * games;
        assert_eq!(
            Score::of(bests.into_values().collect()),
            score(&all[at..at + 3]),
            "scores case {cases}"
        );
        (at, cases) = (at + 3, cases + 1);
    }
    assert_eq!(cases, 8);
}

#[test]
fn the_pairings_are_the_contracts() {
    let all = numbers("pairings");
    let (mut at, mut weeks) = (0, 0);
    while at < all.len() {
        let (s, n) = (all[at], all[at + 1] as usize);
        let bands = &all[at + 2..at + 2 + n];
        let expected = &all[at + 2 + n..at + 2 + 2 * n];
        // Each guild's index in its band, in registration order
        let mut counts = [0; 32];
        let keys: Vec<(i64, i64)> = bands
            .iter()
            .map(|&b| {
                counts[b as usize] += 1;
                (b, counts[b as usize] - 1)
            })
            .collect();
        let found = pairs(counts, word(s));
        assert_eq!(found.len(), n, "week {s}");
        for (g, key) in keys.iter().enumerate() {
            let (_, theirs) = found.iter().find(|(own, _)| own == key).unwrap();
            let theirs = theirs.map_or(0, |t| keys.iter().position(|k| *k == t).unwrap() as i64 + 1);
            assert_eq!(theirs, expected[g], "week {s}, guild {g}");
        }
        at += 2 + 2 * n;
        weeks += 1;
    }
    assert_eq!(weeks, 7);
}

fn hex(n: i64) -> String {
    if n < 0 {
        (-Felt::from(-n)).to_hex_string()
    } else {
        format!("{n:#x}")
    }
}

fn event(name: &str, keys: &[i64], player: Option<i64>, data: &[i64]) -> Value {
    let mut keys: Vec<String> = keys.iter().map(|&k| hex(k)).collect();
    keys.extend(player.map(hex));
    let data: Vec<_> = data.iter().map(|&d| hex(d)).collect();
    json!({"source": "guild", "name": name, "keys": keys, "data": data})
}

/// A player's address: their guild's index and their number in it.
fn player(guild: i64, member: i64) -> i64 {
    0x1000 * (guild + 1) + member
}

/// One guild of a fixture's week: its index, its members' games (None unfinished), then its result: opponent + 1 (0 a
/// bye), total, eleventh, played, outcome, rating after; its members' Cobbles.
struct Guild {
    index: i64,
    games: Vec<Vec<Option<i64>>>,
    result: [i64; 6],
    cobbles: Vec<i64>,
}

/// The fixture's two weeks: each its word's `s` and its guilds in registration order.
fn weeks() -> Vec<(i64, Vec<Guild>)> {
    let all = numbers("weeks");
    let (mut at, mut out) = (0, Vec::new());
    while at < all.len() {
        let (s, n) = (all[at], all[at + 1] as usize);
        at += 2;
        let mut guilds = Vec::new();
        for _ in 0..n {
            let (index, members) = (all[at], all[at + 1] as usize);
            at += 2;
            let mut games = Vec::new();
            for _ in 0..members {
                let count = all[at] as usize;
                games.push(
                    all[at + 1..at + 1 + count]
                        .iter()
                        .map(|&x| (x != 0).then(|| x - 1))
                        .collect(),
                );
                at += 1 + count;
            }
            guilds.push(Guild {
                index,
                games,
                result: [0; 6],
                cobbles: Vec::new(),
            });
        }
        for g in &mut guilds {
            g.result = all[at..at + 6].try_into().unwrap();
            g.result[5] -= OFFSET;
            at += 6;
        }
        for g in &mut guilds {
            g.cobbles = all[at..at + g.games.len()].to_vec();
            at += g.games.len();
        }
        out.push((s, guilds));
    }
    out
}

/// A change to one event of the replay, for the halts: the first event of a name, its data at an index set to a value.
type Change = Option<(&'static str, usize, i64)>;

/// The fixture's weeks as blocks (week numbers 1 and 2, guild ids the indices plus 1): the registrations at the ratings
/// the first week leaves, the pairing, each game entered then recorded (the best and the guild's total as they stand),
/// the settlements (each pair's two events), the claims.
fn blocks(change: Change) -> Value {
    let mut ratings = std::collections::HashMap::new();
    let mut blocks = Vec::new();
    for (w, (s, guilds)) in weeks().iter().enumerate() {
        let week = w as i64 + 1;
        let id = |g: &Guild| g.index + 1;
        let mut counts = [0; 32];
        let register = guilds.iter().map(|g| {
            let rating = *ratings.get(&g.index).unwrap_or(&1_000);
            let band = band_of(rating);
            counts[band as usize] += 1;
            event(
                "JoustRegistered",
                &[week, id(g)],
                None,
                &[0xb, rating, band, counts[band as usize] - 1],
            )
        });
        blocks.push(json!([register.collect::<Vec<_>>()]));
        blocks.push(json!([[event("JoustPaired", &[week], None, &[])]]));
        blocks.last_mut().unwrap()[0][0]["data"] = json!([word(*s).to_hex_string()]);
        let mut games = Vec::new();
        for g in guilds {
            let mut bests = Vec::new();
            for (k, member) in g.games.iter().enumerate() {
                let (p, mut best) = (player(g.index, k as i64), None::<i64>);
                for (j, score) in member.iter().enumerate() {
                    let game_id = 100_000 * week + 1_000 * g.index + 10 * k as i64 + j as i64;
                    games.push(event("JoustEntered", &[week], Some(p), &[id(g), game_id, j as i64 + 1]));
                    let Some(score) = score else { continue };
                    best = Some(best.map_or(*score, |b| b.max(*score)));
                    let total = Score::of(bests.iter().copied().chain(best).collect()).total;
                    games.push(event(
                        "JoustRecorded",
                        &[week],
                        Some(p),
                        &[id(g), game_id, *score, best.unwrap(), total],
                    ));
                }
                bests.extend(best);
            }
        }
        blocks.push(json!([games]));
        let mut settled = Vec::new();
        let mut settlements = Vec::new();
        for g in guilds {
            for g in std::iter::once(g).chain(guilds.iter().filter(|o| o.index + 1 == g.result[0])) {
                if settled.contains(&g.index) {
                    continue;
                }
                settled.push(g.index);
                let before = *ratings.get(&g.index).unwrap_or(&1_000);
                let [opponent, total, _, _, result, after] = g.result;
                settlements.push(event(
                    "JoustSettled",
                    &[week, id(g)],
                    None,
                    &[opponent, total, result, before, after],
                ));
            }
        }
        for g in guilds {
            ratings.insert(g.index, g.result[5]);
        }
        blocks.push(json!([settlements]));
        let claims = guilds.iter().flat_map(|g| {
            let c = g.cobbles.iter().enumerate().filter(|(_, c)| **c != 0);
            c.map(|(k, c)| event("JoustClaimed", &[week], Some(player(g.index, k as i64)), &[id(g), *c]))
                .collect::<Vec<_>>()
        });
        blocks.push(json!([claims.collect::<Vec<_>>()]));
    }
    if let Some((name, at, value)) = change {
        let found = blocks
            .iter_mut()
            .flat_map(|b| b[0].as_array_mut().unwrap().iter_mut())
            .find(|e| e["name"] == name);
        found.unwrap()["data"][at] = json!(hex(value));
    }
    json!(blocks)
}

/// The weeks replayed into a database file of the temporary folder: the indexer, and the file's path.
async fn replayed(name: &str, change: Change) -> (Indexer, String) {
    replayed_at(name, change, 1000).await
}

/// The same, keeping `depth` blocks of history.
async fn replayed_at(name: &str, change: Change, depth: u64) -> (Indexer, String) {
    let path = format!(
        "{}/paved-joust-{}-{name}",
        std::env::temp_dir().display(),
        std::process::id()
    );
    _ = ["", "-wal", "-shm"].map(|suffix| std::fs::remove_file(format!("{path}{suffix}")));
    let case = json!({"name": name, "options": {"depth": depth, "contracts": ["guild"]},
        "steps": [{"mine": blocks(change)}, {"settle": true}]});
    (common::replay(&case, &path).await.0, path)
}

/// A JSON value through a wire type and back.
macro_rules! typed {
    ($t:ty) => {
        |v: Value| serde_json::to_value(serde_json::from_value::<$t>(v).unwrap()).unwrap()
    };
}

/// A route's answer at the indexer's served block, checked against its wire type.
fn read(indexer: &Indexer, db: &rusqlite::Connection, target: &str, typed: fn(Value) -> Value) -> Value {
    let (route, query) = target.split_once('?').unwrap_or((target, ""));
    let parts: Vec<&str> = route.split('/').collect();
    let read = paved_indexer::joust::route(&parts, query).unwrap().unwrap();
    let answer: Value = serde_json::from_str(&read(db, indexer.served.as_ref().unwrap(), None).unwrap()).unwrap();
    let mut whole =
        json!({"version": 1, "status": "ok", "head": {"number": 1, "hash": "0x1", "timestamp": 1}, "behind": 0});
    whole
        .as_object_mut()
        .unwrap()
        .extend(answer.as_object().unwrap().clone());
    assert_eq!(typed(whole.clone()), whole, "{target}: the wire type");
    answer
}

#[tokio::test]
async fn the_parity_weeks_replay_and_the_routes_give_the_contracts_results() {
    let (indexer, path) = replayed("parity", None).await;
    assert_eq!(indexer.status, Status::Ok, "{}", indexer.reason);
    let db = rusqlite::Connection::open(&path).unwrap();
    let mut before = std::collections::HashMap::new();
    for (w, (_, guilds)) in weeks().iter().enumerate() {
        let week = w + 1;
        for g in guilds {
            let [opponent, total, eleventh, played, result, after] = g.result;
            let viewer = format!("{:#066x}", player(g.index, 0));
            let answer = read(
                &indexer,
                &db,
                &format!("/v1/joust/weeks/{week}/guilds/{}?viewer={viewer}", g.index + 1),
                typed!(JoustWeekAnswer),
            );
            let side = &answer["side"];
            let rating = *before.get(&g.index).unwrap_or(&1_000);
            assert_eq!(
                [&side["total"], &side["eleventh"], &side["played"], &side["rating"]],
                [&json!(total), &json!(eleventh), &json!(played), &json!(rating)],
                "week {week} guild {}",
                g.index
            );
            assert_eq!(side["settlement"]["outcome"], json!(result));
            assert_eq!(side["settlement"]["after"], json!(after));
            assert_eq!(
                (answer["bye"].as_bool().unwrap(), result == BYE),
                (opponent == 0, opponent == 0)
            );
            assert_eq!(
                answer["opponent"]["guild_id"],
                if opponent == 0 { Value::Null } else { json!(opponent) }
            );
            let top = side["top"].as_array().unwrap();
            assert!(top.len() <= 10 && top.windows(2).all(|t| t[0]["best"].as_i64() >= t[1]["best"].as_i64()));
            let claimed = answer["me"]["claim"]["cobbles"].as_i64().unwrap_or(0);
            assert_eq!(
                claimed, g.cobbles[0],
                "week {week} guild {}: the first member's claim",
                g.index
            );
        }
        for g in guilds {
            before.insert(g.index, g.result[5]);
        }
    }
    let (_, last) = &weeks()[1];
    let ranking = read(
        &indexer,
        &db,
        "/v1/joust/ranking?limit=3&offset=2&guild=1",
        typed!(JoustRankingAnswer),
    );
    let mut expected: Vec<(i64, i64)> = last.iter().map(|g| (-g.result[5], g.index + 1)).collect();
    expected.sort();
    assert_eq!(
        (ranking["jousts"].as_i64(), ranking["guilds"].as_i64()),
        (Some(2), Some(7))
    );
    let page: Vec<_> = ranking["entries"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| (-e["rating"].as_i64().unwrap(), e["guild_id"].as_i64().unwrap()))
        .collect();
    assert_eq!(page, expected[2..5]);
    let place = expected.iter().position(|e| e.1 == 1).unwrap() + 1;
    assert_eq!(ranking["own"]["place"], json!(place));
    // A game of guild 0's first member in week 1, its result as recorded; an unfinished one, not recorded
    let game = read(&indexer, &db, "/v1/joust/games/100000", typed!(JoustGameAnswer));
    assert_eq!(
        (game["recorded"].as_bool(), game["best_before"].clone()),
        (Some(true), Value::Null)
    );
    let unfinished = 100_000 + 10 * 11;
    let game = read(
        &indexer,
        &db,
        &format!("/v1/joust/games/{unfinished}"),
        typed!(JoustGameAnswer),
    );
    assert_eq!(
        (game["recorded"].as_bool(), game["score"].clone()),
        (Some(false), Value::Null)
    );
}

/// Every route of the replayed weeks: each guild's week with its first and its last member as the viewer, the ranking,
/// and the kept games.
fn answers(indexer: &Indexer, db: &rusqlite::Connection) -> Vec<Value> {
    let mut out = Vec::new();
    for (w, (_, guilds)) in weeks().iter().enumerate() {
        for g in guilds {
            for k in [0, g.games.len() as i64 - 1] {
                let viewer = format!("{:#066x}", player(g.index, k));
                let target = format!("/v1/joust/weeks/{}/guilds/{}?viewer={viewer}", w + 1, g.index + 1);
                out.push(read(indexer, db, &target, typed!(JoustWeekAnswer)));
            }
        }
    }
    out.push(read(
        indexer,
        db,
        "/v1/joust/ranking?limit=100&guild=3",
        typed!(JoustRankingAnswer),
    ));
    out
}

#[tokio::test]
async fn a_settled_week_below_the_floor_keeps_its_standing_only() {
    let (whole, path) = replayed("kept", None).await;
    let (compacted, compacted_path) = replayed_at("compacted", None, 1).await;
    assert_eq!(compacted.status, Status::Ok, "{}", compacted.reason);
    let (db, small) = (
        rusqlite::Connection::open(&path).unwrap(),
        rusqlite::Connection::open(&compacted_path).unwrap(),
    );
    for (a, b) in answers(&whole, &db).iter().zip(answers(&compacted, &small)) {
        assert_eq!(a, &b);
    }
    let count = |db: &rusqlite::Connection, sql: &str| db.query_row(sql, [], |r| r.get::<_, i64>(0)).unwrap();
    let games = "SELECT count(*) FROM joust_games";
    let players = "SELECT count(*) FROM (SELECT DISTINCT week, player FROM joust_games)";
    // Every game kept at depth 1000; at depth 1, one per player but for the unfinished games
    let (all, kept, jousters) = (count(&db, games), count(&small, games), count(&small, players));
    assert!(kept < all, "{kept} of {all}");
    assert_eq!(kept, jousters, "one game per player and week");
    let best =
        "SELECT count(*) FROM joust_games g WHERE score IS NOT NULL AND score < (SELECT max(score) FROM joust_games o
                WHERE o.week = g.week AND o.player = g.player)";
    assert_eq!(count(&small, best), 0, "only bests kept");
    // A kept game still answers; a deleted one is not found
    let kept_id = count(&small, "SELECT min(game_id) FROM joust_games");
    let ids = |db: &rusqlite::Connection| {
        let mut statement = db.prepare("SELECT game_id FROM joust_games").unwrap();
        let ids = statement.query_map([], |r| r.get::<_, i64>(0)).unwrap();
        ids.collect::<rusqlite::Result<std::collections::BTreeSet<i64>>>()
            .unwrap()
    };
    let gone = *ids(&db).difference(&ids(&small)).next().unwrap();
    let route = format!("/v1/joust/games/{gone}");
    let parts: Vec<&str> = route.split('/').collect();
    let read_gone = paved_indexer::joust::route(&parts, "").unwrap().unwrap();
    assert!(
        read_gone(&small, compacted.served.as_ref().unwrap(), None).is_err(),
        "{route}: not found"
    );
    let target = format!("/v1/joust/games/{kept_id}");
    assert_eq!(
        read(&whole, &db, &target, typed!(JoustGameAnswer)),
        read(&compacted, &small, &target, typed!(JoustGameAnswer))
    );
}

#[tokio::test]
async fn the_stores_checks_halt() {
    // The first claim's Cobbles, the other amount: 50 for 15, 15 for 50
    let first = weeks()[0]
        .1
        .iter()
        .flat_map(|g| g.cobbles.clone())
        .find(|&c| c != 0)
        .unwrap();
    let cases: [(&str, Change, &str); 6] = [
        ("rating", Some(("JoustRegistered", 1, 1_016)), "JoustRegistered"),
        ("game", Some(("JoustEntered", 2, 2)), "not their next"),
        ("total", Some(("JoustRecorded", 4, 1)), "the indexer has"),
        ("settled", Some(("JoustSettled", 1, 1)), "JoustSettled"),
        ("opponent", Some(("JoustSettled", 0, 99)), "the pairing gives"),
        ("cobbles", Some(("JoustClaimed", 1, 65 - first)), "JoustClaimed"),
    ];
    for (name, change, reason) in cases {
        let (indexer, _) = replayed(name, change).await;
        assert_eq!(indexer.status, Status::Halted, "{name}");
        assert!(indexer.reason.contains(reason), "{name}: {}", indexer.reason);
    }
}

#[test]
fn the_decoder_bounds_the_band_the_game_the_outcome_and_the_cobbles() {
    let texts = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    let check = |name: &str, keys: &[&str], data: &[&str]| {
        let event = Indexed::ALL.into_iter().find(|e| e.name() == name).unwrap();
        let mut keys = texts(keys);
        keys.insert(0, event.selector().into());
        paved_indexer::decode::check(event, &keys, &texts(data)).map_err(|e| e.0)
    };
    let minus_one = (-Felt::ONE).to_hex_string();
    assert_eq!(
        check("JoustRegistered", &["0x1", "0x2"], &["0xb", &minus_one, "0x0", "0x0"]),
        Ok(true)
    );
    let refused = [
        check("JoustRegistered", &["0x1", "0x2"], &["0xb", "0x80000000", "0x0", "0x0"]),
        check("JoustRegistered", &["0x1", "0x2"], &["0xb", "0x3e8", "0x20", "0x0"]),
        check("JoustEntered", &["0x1", "0xa"], &["0x2", "0x5", "0x4"]),
        check(
            "JoustRecorded",
            &["0x1", "0xa"],
            &["0x2", "0x5", "0x64", "0x63", "0x64"],
        ),
        check(
            "JoustSettled",
            &["0x1", "0x2"],
            &["0x3", "0x0", "0x5", "0x3e8", "0x3e8"],
        ),
        check("JoustClaimed", &["0x1", "0xa"], &["0x2", "0x14"]),
    ];
    let reasons = ["not an i32", "band 32", "game 4", "best 99", "outcome 5", "20 cobbles"];
    for (refused, reason) in refused.into_iter().zip(reasons) {
        assert!(refused.as_ref().unwrap_err().contains(reason), "{refused:?}");
    }
}
