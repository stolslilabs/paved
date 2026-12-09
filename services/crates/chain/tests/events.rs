//! The events' catalogue (#1224): the selectors derived from the names, the routing (`events.test.ts`'s cases), the check
//! of every indexed event's members against `contracts/abis/*.json`, and the lists compared with `events.ts`'s.

// A test crate: its helpers fail the test by panicking (clippy.toml allows it inside the `#[test]` functions only).
#![allow(clippy::expect_used, clippy::unwrap_used)]

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use paved_chain::events::{DecodeError, IGNORED, IGNORED_SELECTORS, INDEXED, Indexed, RUST_ONLY, STRUCTS, felt, route};
use paved_chain::{Source, selector};
use serde_json::Value;

fn repo(path: &str) -> String {
    let full = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..").join(path);
    std::fs::read_to_string(&full).unwrap_or_else(|e| panic!("{}: {e}", full.display()))
}

/// The committed ABIs of the contracts the indexer reads, with their source.
const CONTRACTS: [(&str, Source); 16] = [
    ("Challenge", Source::Challenge),
    ("Account", Source::Account),
    ("Missions", Source::Missions),
    ("Economy", Source::Economy),
    ("Collection", Source::Collection),
    ("Arena", Source::Arena),
    ("Vault", Source::Vault),
    ("Avatar", Source::Avatar),
    ("Guild", Source::Guild),
    ("Matchmaker", Source::Matchmaker),
    ("Village", Source::Village),
    ("Trial", Source::Trial),
    ("Tournament", Source::Tournament),
    ("Voyage", Source::Voyage),
    ("Masterpiece", Source::Masterpiece),
    ("Colossus", Source::Colossus),
];

fn abi(contract: &str) -> Value {
    serde_json::from_str(&repo(&format!("contracts/abis/{contract}.json"))).unwrap()
}

fn short(path: &str) -> &str {
    path.rsplit("::").next().unwrap_or(path)
}

/// A type as `Indexed::members` writes it: each path cut to its last segment, `Span::<T>` as `Span<T>`.
fn type_of(path: &str) -> String {
    let mut out = String::new();
    let mut run = String::new();
    let flush = |run: &mut String, out: &mut String| {
        let trimmed = run.trim_end_matches("::");
        out.push_str(short(trimmed));
        run.clear();
    };
    for c in path.chars() {
        if c.is_ascii_alphanumeric() || c == '_' || c == ':' {
            run.push(c);
        } else {
            flush(&mut run, &mut out);
            out.push(c);
        }
    }
    flush(&mut run, &mut out);
    out
}

fn spec(members: &[Value], with_kind: bool) -> String {
    let member = |m: &Value| {
        let name = m["name"].as_str().unwrap();
        let ty = type_of(m["type"].as_str().unwrap());
        match (with_kind, m["kind"].as_str()) {
            (true, Some("key")) => format!("k {name} {ty}"),
            (true, Some("data")) => format!("d {name} {ty}"),
            (true, kind) => format!("{kind:?} {name} {ty}"),
            (false, _) => format!("{name} {ty}"),
        }
    };
    members.iter().map(member).collect::<Vec<_>>().join(", ")
}

/// What `abis` (contract name, source, ABI) disagree on with the catalogue, one line each, naming the event. Each ABI is read
/// from its root `Event` enum, as the contract emits: a flat variant opens a component's enum, a nested one is emitted with
/// its variant's name as the first key, so it must be a struct event of that name. The struct types of an event's members
/// are read in its own ABI.
fn check(abis: &[(&str, Source, Value)]) -> Vec<String> {
    let mut problems = Vec::new();
    let mut declared = BTreeSet::new();
    for (contract, source, abi) in abis {
        let items = abi.as_array().unwrap();
        let find = |kind: &str, path: &str| {
            items
                .iter()
                .find(|i| i["type"] == "event" && i["name"] == path && i["kind"] == kind)
        };
        let variants = |item: &Value| item["variants"].as_array().unwrap().clone();
        let enums: Vec<_> = items
            .iter()
            .filter(|i| i["type"] == "event" && i["kind"] == "enum")
            .collect();
        let inner: BTreeSet<_> = enums
            .iter()
            .flat_map(|e| variants(e))
            .map(|v| v["type"].to_string())
            .collect();
        let mut stack: Vec<_> = enums
            .into_iter()
            .filter(|e| !inner.contains(&e["name"].to_string()))
            .collect();
        if stack.len() != 1 {
            problems.push(format!("({contract}): {} root event enums, expected 1", stack.len()));
        }
        while let Some(item) = stack.pop() {
            for variant in variants(item) {
                let (name, ty) = (variant["name"].as_str().unwrap(), variant["type"].as_str().unwrap());
                let target = match variant["kind"].as_str() {
                    Some("flat") => find("enum", ty).map(|e| stack.push(e)).map(|_| None),
                    Some("nested") => find("struct", ty).filter(|_| short(ty) == name).map(Some),
                    _ => None,
                };
                let Some(target) = target else {
                    problems.push(format!(
                        "{name} ({contract}): a variant emitted under another first key ({ty})"
                    ));
                    continue;
                };
                let Some(event) = target else { continue };
                if source.filtered().is_some_and(|names| !names.contains(&name)) {
                    continue;
                }
                let Some(indexed) = Indexed::ALL.into_iter().find(|e| e.name() == name) else {
                    if !IGNORED.contains(&name) {
                        problems.push(format!("{name} ({contract}): neither indexed nor ignored"));
                    }
                    continue;
                };
                if !indexed.emitters().contains(source) {
                    continue;
                }
                declared.insert(name.to_owned());
                let members = event["members"].as_array().unwrap();
                let found = spec(members, true);
                if found != indexed.members() {
                    problems.push(format!(
                        "{name} ({contract}): the ABI has [{found}], expected [{}]",
                        indexed.members()
                    ));
                }
                for (struct_name, expected) in STRUCTS {
                    let words = |m: &Value| type_of(m["type"].as_str().unwrap());
                    let used = members.iter().map(words).any(|ty| {
                        ty.split(|c: char| !c.is_ascii_alphanumeric() && c != '_')
                            .any(|t| t == *struct_name)
                    });
                    let own = items
                        .iter()
                        .find(|i| i["type"] == "struct" && short(i["name"].as_str().unwrap()) == *struct_name);
                    let found = own.map(|s| spec(s["members"].as_array().unwrap(), false));
                    if used && found.as_deref() != Some(*expected) {
                        problems.push(format!(
                            "{name} ({contract}): struct {struct_name} has {found:?}, expected [{expected}]"
                        ));
                    }
                }
            }
        }
    }
    for event in Indexed::ALL {
        if !declared.contains(event.name()) {
            problems.push(format!("{}: declared by no ABI of its emitters", event.name()));
        }
    }
    problems
}

/// The committed ABIs, then the events of OpenZeppelin's account (`openzeppelin_account` 4.0.1's `AccountComponent`, as
/// its preset embeds it, flat), which every account emits (`Source::Accounts`): no ABI of the repository has them.
fn committed() -> Vec<(&'static str, Source, Value)> {
    let account = include_str!("fixtures/oz-account-4.0.1-events.json");
    CONTRACTS
        .into_iter()
        .map(|(name, source)| (name, source, abi(name)))
        .chain([(
            "OpenZeppelin account",
            Source::Accounts,
            serde_json::from_str(account).unwrap(),
        )])
        .collect()
}

#[test]
fn every_event_of_the_abis_is_known_and_every_indexed_one_has_the_members_the_decoders_read() {
    let problems = check(&committed());
    assert!(problems.is_empty(), "{}", problems.join("\n"));
}

#[test]
fn a_changed_abi_fails_the_check_and_names_the_event() {
    let edit = |contract: &str, change: &dyn Fn(&mut Value)| {
        let mut abis = committed();
        let (_, _, abi) = abis.iter_mut().find(|(name, ..)| *name == contract).unwrap();
        change(abi);
        check(&abis)
    };
    fn find_event<'a>(abi: &'a mut Value, name: &str) -> &'a mut Value {
        abi.as_array_mut()
            .unwrap()
            .iter_mut()
            .find(|i| i["type"] == "event" && i["kind"] == "struct" && short(i["name"].as_str().unwrap()) == name)
            .unwrap()
    }

    // A member's type widened.
    let problems = edit("Challenge", &|abi| {
        find_event(abi, "GameSpawned")["members"][2]["type"] = "core::integer::u16".into()
    });
    assert_eq!(problems.len(), 1, "{problems:?}");
    assert!(problems[0].starts_with("GameSpawned (Challenge): "), "{problems:?}");
    // A member moved from the data to the keys.
    let problems = edit("Economy", &|abi| {
        find_event(abi, "Settled")["members"][2]["kind"] = "key".into()
    });
    assert!(problems[0].starts_with("Settled (Economy): "), "{problems:?}");
    // A member added at the end.
    let problems = edit("Vault", &|abi| {
        let members = find_event(abi, "Claimed")["members"].as_array_mut().unwrap();
        members.push(serde_json::json!({ "name": "fee", "type": "core::integer::u16", "kind": "data" }));
    });
    assert!(problems[0].starts_with("Claimed (Vault): "), "{problems:?}");
    // An event renamed: the old name is no longer declared, the new one is unknown.
    let problems = edit("Avatar", &|abi| {
        find_event(abi, "Renamed")["name"] = "paved::systems::avatar::Avatar::NameSet".into()
    });
    assert!(
        problems.contains(&"Renamed: declared by no ABI of its emitters".to_owned()),
        "{problems:?}"
    );
    // A new event of a contract read whole.
    let problems = edit("Account", &|abi| {
        let path = "paved::components::hall::HallComponent::Razed";
        let mut new = find_event(abi, "Founded").clone();
        new["name"] = path.into();
        let items = abi.as_array_mut().unwrap();
        let hall = items
            .iter_mut()
            .find(|i| i["name"] == "paved::components::hall::HallComponent::Event");
        let variant = serde_json::json!({ "name": "Razed", "type": path, "kind": "nested" });
        hall.unwrap()["variants"].as_array_mut().unwrap().push(variant);
        items.push(new);
    });
    assert_eq!(problems, ["Razed (Account): neither indexed nor ignored"]);
    // A struct of a member changed.
    let problems = edit("Missions", &|abi| {
        let items = abi.as_array_mut().unwrap();
        let schedule = items
            .iter_mut()
            .find(|i| i["type"] == "struct" && short(i["name"].as_str().unwrap()) == "QuestSchedule");
        schedule.unwrap()["members"].as_array_mut().unwrap().pop();
    });
    assert!(
        problems[0].starts_with("QuestDefined (Missions): struct QuestSchedule "),
        "{problems:?}"
    );
    // A struct changed in one contract only, the others keeping theirs.
    let problems = edit("Economy", &|abi| {
        let items = abi.as_array_mut().unwrap();
        let u256 = items
            .iter_mut()
            .find(|i| i["type"] == "struct" && i["name"] == "core::integer::u256");
        u256.unwrap()["members"][0]["type"] = "core::integer::u64".into();
    });
    assert!(
        problems.len() > 1 && problems.iter().all(|p| p.contains("(Economy): struct u256 ")),
        "{problems:?}"
    );
    // A component's events nested instead of flat: they would be emitted under the component's variant name.
    let problems = edit("Challenge", &|abi| {
        let items = abi.as_array_mut().unwrap();
        let root = items
            .iter_mut()
            .find(|i| i["name"] == "paved::systems::challenge::Challenge::Event")
            .unwrap();
        let paved = root["variants"]
            .as_array_mut()
            .unwrap()
            .iter_mut()
            .find(|v| v["name"] == "PavedEvent")
            .unwrap();
        paved["kind"] = "nested".into();
    });
    assert_eq!(
        problems,
        [
            "PavedEvent (Challenge): a variant emitted under another first key (paved::events::Event)",
            "GameSpawned: declared by no ABI of its emitters",
            "GameOver: declared by no ABI of its emitters",
            "Scored: declared by no ABI of its emitters",
        ]
    );
}

#[test]
fn the_selectors_are_derived_from_the_names() {
    for event in Indexed::ALL {
        assert_eq!(event.selector(), selector(event.name()), "{}", event.name());
    }
    assert_eq!(IGNORED_SELECTORS.len(), IGNORED.len());
    for ((name, sel), ignored) in IGNORED_SELECTORS.iter().zip(IGNORED) {
        assert_eq!(name, ignored);
        assert_eq!(*sel, selector(name), "{name}");
    }
    // A selector as starknet.js gives it (events.test.ts).
    let minters = IGNORED_SELECTORS
        .iter()
        .find(|(name, _)| *name == "MintersSet")
        .unwrap()
        .1;
    assert_eq!(
        minters,
        "0x2632a922cf815e41989d3cf4de3982c06135cb9800aae1009c741731db43102"
    );
    assert_eq!(Indexed::ALL.map(Indexed::name).as_slice(), INDEXED);
}

#[test]
fn routing_skips_the_ignored_and_the_past_events_and_refuses_the_rest() {
    let sel = |event: Indexed| Some(event.selector());
    for source in Source::ALL {
        for (name, ignored) in IGNORED_SELECTORS {
            assert_eq!(route(source, Some(ignored)), Ok(None), "{name} from {source:?}");
        }
        // An unknown name, no key, a key that is not a felt: a halt.
        let unknown = selector("Unknown");
        let refused = |sel: Option<&str>| DecodeError::UnknownSelector {
            source,
            selector: sel.map(str::to_owned),
        };
        assert_eq!(route(source, Some(&unknown)), Err(refused(Some(&unknown))));
        assert_eq!(route(source, None), Err(refused(None)));
        assert_eq!(route(source, Some("0xzz")), Err(refused(Some("0xzz"))));
        let prime = "0x800000000000011000000000000000000000000000000000000000000000001";
        assert_eq!(route(source, Some(prime)), Err(refused(Some(prime))));
    }
    // A selector written with leading zeros or in capitals is the same selector.
    let padded = format!("0x{:0>64}", &Indexed::GameSpawned.selector()[2..])
        .to_uppercase()
        .replace("0X", "0x");
    assert_eq!(route(Source::Challenge, Some(&padded)), Ok(Some(Indexed::GameSpawned)));

    for event in Indexed::ALL {
        for source in Source::ALL {
            let expected = if event.emitters().contains(&source) && !event.past_from(source) {
                Ok(Some(event))
            } else if event.past_from(source) || event == Indexed::Claimed {
                Ok(None)
            } else {
                Err(DecodeError::WrongEmitter { event, source })
            };
            assert_eq!(route(source, sel(event)), expected, "{} from {source:?}", event.name());
        }
    }
    // The cases events.test.ts names.
    assert_eq!(route(Source::Arena, sel(Indexed::GameOver)), Ok(None));
    assert_eq!(route(Source::Challenge, sel(Indexed::QuestDefined)), Ok(None));
    assert_eq!(
        route(Source::Setup, sel(Indexed::QuestDefined)),
        Ok(Some(Indexed::QuestDefined))
    );
    assert_eq!(route(Source::Challenge, sel(Indexed::Claimed)), Ok(None));
    assert_eq!(route(Source::Vault, sel(Indexed::Claimed)), Ok(Some(Indexed::Claimed)));
    let economy = route(Source::Economy, sel(Indexed::EconomySet)).unwrap_err();
    assert_eq!(
        economy.to_string(),
        "EconomySet emitted by economy, which does not emit it"
    );
    assert_eq!(felt("0x0"), Some("0x0".into()));
    assert_eq!(felt("0x"), None);
}

/// The text of `events.ts` from the line that starts with `start` to the next line that closes it, its comments dropped.
fn block<'a>(text: &'a str, start: &str) -> Vec<&'a str> {
    let lines = text.lines().skip_while(|line| !line.starts_with(start)).skip(1);
    let lines = lines.take_while(|line| !(line.starts_with(']') || line.starts_with('}')));
    lines.map(|line| line.split("//").next().unwrap_or("")).collect()
}

fn quoted(text: &str) -> Vec<String> {
    text.split('"').skip(1).step_by(2).map(str::to_owned).collect()
}

/// A `Record<…, string[]>` block: each `key: [...]` entry, its list possibly over several lines.
fn record(lines: &[&str]) -> BTreeMap<String, Vec<String>> {
    let text = lines.join(" ");
    let mut out = BTreeMap::new();
    for entry in text.split(']') {
        if let Some((key, list)) = entry.split_once(": [") {
            let key = key.trim().trim_start_matches(',').trim();
            out.insert(key.to_owned(), quoted(list));
        }
    }
    out
}

fn sources(list: &[Source]) -> Vec<String> {
    list.iter().map(|s| s.name().to_owned()).collect()
}

#[test]
fn the_lists_are_those_of_the_typescript_indexer() {
    let ts = repo("packages/indexer/src/events.ts");
    // The events only this indexer reads are not indexed there: the estate's (#1228, `RUST_ONLY`) are ignored there, the
    // guilds' (#1230, of a source only this indexer reads, `Source::rust_only`) are not known at all.
    let ours = |e: &Indexed| !RUST_ONLY.contains(e) && !e.emitters().iter().all(|s| s.rust_only());
    let all = Indexed::ALL.into_iter().filter(ours);
    let sources_ts = Source::ALL.into_iter().filter(|s| !s.rust_only());
    assert_eq!(
        quoted(&block(&ts, "const INDEXED").join(" ")),
        all.clone().map(|e| e.name().to_owned()).collect::<Vec<_>>(),
        "INDEXED"
    );
    let rust_only = |name: &String| RUST_ONLY.iter().any(|e| e.name() == name);
    let (skipped, theirs): (Vec<_>, Vec<_>) = quoted(&block(&ts, "export const IGNORED").join(" "))
        .into_iter()
        .partition(rust_only);
    assert_eq!(theirs, names(IGNORED), "IGNORED");
    assert_eq!(skipped.len(), RUST_ONLY.len(), "RUST_ONLY is IGNORED there");

    let emitters = record(&block(&ts, "export const EMITTERS"));
    let ours: BTreeMap<_, _> = all.map(|e| (e.name().to_owned(), sources(e.emitters()))).collect();
    assert_eq!(emitters, ours, "EMITTERS");

    let filtered = record(&block(&ts, "export const FILTERED"));
    let ours: BTreeMap<_, _> = sources_ts
        .clone()
        .filter_map(|s| s.filtered().map(|list| (s.name().to_owned(), names(list))))
        .collect();
    assert_eq!(filtered, ours, "FILTERED");

    let past = record(&block(&ts, "const PAST_FROM"));
    let ours: BTreeMap<_, _> = sources_ts
        .clone()
        .map(|s| {
            (
                s.name().to_owned(),
                Indexed::ALL
                    .into_iter()
                    .filter(|e| e.past_from(s) && !RUST_ONLY.contains(e))
                    .map(|e| e.name().to_owned())
                    .collect::<Vec<_>>(),
            )
        })
        .filter(|(_, events)| !events.is_empty())
        .collect();
    assert_eq!(past, ours, "PAST_FROM");

    let elsewhere = ts
        .lines()
        .find(|line| line.starts_with("const PAST_ELSEWHERE"))
        .unwrap();
    let ours: Vec<_> = Indexed::ALL
        .into_iter()
        .filter(|e| e.past_elsewhere())
        .map(|e| e.name().to_owned())
        .collect();
    assert_eq!(quoted(elsewhere), ours, "PAST_ELSEWHERE");

    let ts_sources = ts
        .lines()
        .find(|line| line.starts_with("export const SOURCES"))
        .unwrap();
    assert_eq!(quoted(ts_sources), sources(&sources_ts.collect::<Vec<_>>()), "SOURCES");
}

fn names(list: &[&str]) -> Vec<String> {
    list.iter().map(|n| (*n).to_owned()).collect()
}
