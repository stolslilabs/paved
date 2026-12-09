//! The deployment file (`deployment.test.ts`, ported one for one), and the hash of its addresses.

// A test crate: its helpers fail the test by panicking (clippy.toml allows it inside the `#[test]` functions only).
#![allow(clippy::expect_used, clippy::unwrap_used)]

use std::path::{Path, PathBuf};

use paved_chain::deployment::{Addresses, Deployment, default_rpc_url, parse_deployment, read_deployment};
use serde_json::{Value, json};

fn committed(network: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join(format!("../../../contracts/deployments/{network}.json"))
}

/// A deployment file as `scripts/deploy.sh devnet` writes it (the fields the indexer reads).
fn file() -> Value {
    json!({
        "network": "devnet",
        "chain_id": "0x534e5f5345504f4c4941",
        "rpc_url": "http://127.0.0.1:5050",
        "deployed_block": 6,
        "contracts": {
            "Account": { "address": "0x0003" },
            "Challenge": { "address": "0x1" },
            "Missions": { "address": "0x2" },
            // A past contract (D-21): not read.
            "Tutorial": { "address": "0x7" },
            "Economy": { "address": "0x4" },
            "Collection": { "address": "0x6" },
            "PavedToken": { "address": "0x5" },
        },
    })
}

fn with(change: impl FnOnce(&mut serde_json::Map<String, Value>)) -> Value {
    let mut file = file();
    change(file["contracts"].as_object_mut().unwrap());
    file
}

fn refused(file: &Value) -> String {
    parse_deployment(file).unwrap_err().to_string()
}

#[test]
fn the_committed_files_give_the_required_addresses_the_start_block_and_the_chain() {
    for network in ["devnet", "sepolia"] {
        let raw: Value = serde_json::from_str(&std::fs::read_to_string(committed(network)).unwrap()).unwrap();
        let contracts = &raw["contracts"];
        let deployment = read_deployment(&committed(network)).unwrap();
        let of = |name: &str| paved_chain::canonical(contracts[name]["address"].as_str().unwrap()).unwrap();
        // A file from before #1182 names its one Setup as both.
        let setup = |name: &str| {
            if contracts.get(name).is_some() {
                of(name)
            } else {
                of("Setup")
            }
        };
        assert_eq!(deployment.network, network);
        assert_eq!(deployment.deployed_block, raw["deployed_block"].as_u64().unwrap());
        assert_eq!(deployment.addresses.challenge, of("Challenge"));
        assert_eq!(deployment.addresses.account, setup("Account"));
        assert_eq!(deployment.addresses.missions, setup("Missions"));
        assert_eq!(deployment.addresses.economy, of("Economy"));
        assert_eq!(deployment.addresses.vault, contracts.get("Vault").map(|_| of("Vault")));
        assert_eq!(default_rpc_url(&deployment).is_some(), network == "devnet");
    }
    assert_eq!(
        read_deployment(&committed("devnet")).unwrap().chain_id,
        "0x534e5f5345504f4c4941"
    );
}

#[test]
fn the_addresses_are_canonical_and_the_other_contracts_of_the_file_are_not_read() {
    assert_eq!(
        parse_deployment(&file()).unwrap(),
        Deployment {
            network: "devnet".into(),
            chain_id: "0x534e5f5345504f4c4941".into(),
            rpc_url: Some("http://127.0.0.1:5050".into()),
            deployed_block: 6,
            addresses: Addresses {
                challenge: "0x1".into(),
                account: "0x3".into(),
                missions: "0x2".into(),
                economy: "0x4".into(),
                collection: Some("0x6".into()),
                arena: None,
                vault: None,
                avatar: None,
                guild: None,
                matchmaker: None,
                village: None,
                trial: None,
                tournament: None,
                voyage: None,
                masterpiece: None,
                colossus: None,
                key_history: false,
            },
        }
    );
    // `"key_history": true` reads every account's key events: another configuration, so another hash.
    let mut keys = file();
    keys["key_history"] = json!(true);
    let addresses = parse_deployment(&keys).unwrap().addresses;
    assert!(addresses.key_history);
    assert_ne!(addresses.hash(), parse_deployment(&file()).unwrap().addresses.hash());
}

#[test]
fn what_is_missing_is_named_and_nothing_else() {
    assert_eq!(refused(&Value::Null), "the deployment file is not a JSON object");
    let mut text_block = file();
    text_block["deployed_block"] = json!("5");
    assert_eq!(refused(&text_block), "the deployment file has no deployed_block");
    let mut numeric_chain = file();
    numeric_chain["chain_id"] = json!(5);
    assert_eq!(refused(&numeric_chain), "the deployment file has no chain_id");
    assert!(refused(&with(|c| _ = c.insert("Challenge".into(), json!({})))).ends_with("Challenge"));
    // Required since #1182: Account and Missions, each; a bad one is refused.
    assert!(refused(&with(|c| _ = c.remove("Account"))).ends_with("Account"));
    assert!(refused(&with(|c| _ = c.insert("Account".into(), json!({ "address": "0x0" })))).ends_with("Account"));
    assert!(refused(&with(|c| _ = c.remove("Missions"))).ends_with("Missions"));
    // A file from before #1182 names the one Setup that held both: read as both. With either of the two, Setup is not read.
    let setup_only = with(|c| {
        c.remove("Account");
        c.remove("Missions");
        c.insert("Setup".into(), json!({ "address": "0x0009" }));
    });
    let addresses = parse_deployment(&setup_only).unwrap().addresses;
    assert_eq!(
        (addresses.account.as_str(), addresses.missions.as_str()),
        ("0x9", "0x9")
    );
    let with_one = with(|c| {
        c.remove("Missions");
        c.insert("Setup".into(), json!({ "address": "0x9" }));
    });
    assert!(refused(&with_one).ends_with("Missions"));
    assert!(
        refused(&with(|c| {
            c.remove("Account");
            c.remove("Missions");
        }))
        .ends_with("Account")
    );
    // Required since E3: a deployment without its Economy would index half of each paid game.
    assert!(refused(&with(|c| _ = c.remove("Economy"))).ends_with("Economy"));
    assert!(refused(&with(|c| _ = c.insert("Economy".into(), json!({ "address": "0x0" })))).ends_with("Economy"));
    // Optional since E5b: without a Collection the mints are not read, but a bad address is still refused.
    assert_eq!(
        parse_deployment(&with(|c| _ = c.remove("Collection")))
            .unwrap()
            .addresses
            .collection,
        None
    );
    assert!(refused(&with(|c| _ = c.insert("Collection".into(), json!({ "address": "0x0" })))).ends_with("Collection"));
    let missing = read_deployment(Path::new("/nonexistent/devnet.json"))
        .unwrap_err()
        .to_string();
    assert!(missing.starts_with("cannot read the deployment file"));
}

#[test]
fn the_vault_arena_and_avatar_are_optional_read_when_named_canonical_and_a_bad_address_is_refused() {
    assert_eq!(parse_deployment(&file()).unwrap().addresses.vault, None);
    for (name, field) in [("Vault", 0), ("Arena", 1), ("Avatar", 2)] {
        let read = parse_deployment(&with(|c| _ = c.insert(name.into(), json!({ "address": "0x00007777" })))).unwrap();
        let address = [read.addresses.vault, read.addresses.arena, read.addresses.avatar][field].clone();
        assert_eq!(address.as_deref(), Some("0x7777"));
        assert!(refused(&with(|c| _ = c.insert(name.into(), json!({ "address": "0x0" })))).ends_with(name));
        assert!(refused(&with(|c| _ = c.insert(name.into(), json!({})))).ends_with(name));
    }
}

#[test]
fn only_a_local_network_gives_a_default_node() {
    let base = parse_deployment(&file()).unwrap();
    assert_eq!(default_rpc_url(&base), Some("http://127.0.0.1:5050"));
    let at = |network: &str, url: Option<&str>| Deployment {
        network: network.into(),
        rpc_url: url.map(Into::into),
        ..base.clone()
    };
    assert_eq!(default_rpc_url(&at("sepolia", Some("http://127.0.0.1:5050"))), None);
    assert_eq!(default_rpc_url(&at("devnet", Some("https://rpc.example.com"))), None);
    assert_eq!(
        default_rpc_url(&at("devnet", Some("http://127.0.0.1:5050@evil:80"))),
        None
    );
    assert_eq!(
        default_rpc_url(&at("devnet", Some("http://localhost/rpc"))),
        Some("http://localhost/rpc")
    );
    assert_eq!(
        default_rpc_url(&at("devnet", Some("http://[::1]:5050/"))),
        Some("http://[::1]:5050/")
    );
    assert_eq!(default_rpc_url(&at("devnet", None)), None);
}

/// The store's `meta` hash, as the TypeScript store's `deploymentHash` gives it for the same addresses (its body, the
/// sha256 of the canonical addresses joined by commas, run in Node on 2026-12-03), so a database keeps its hash across
/// the port.
#[test]
fn the_hash_of_the_addresses_is_the_typescript_one() {
    let addresses = parse_deployment(&file()).unwrap().addresses;
    assert_eq!(addresses.hash(), TS_HASH_OF_FILE);
    let vault = Addresses {
        vault: Some("0x7777".into()),
        ..addresses.clone()
    };
    assert_eq!(vault.hash(), TS_HASH_WITH_VAULT);
    assert_ne!(vault.hash(), addresses.hash());
}

const TS_HASH_OF_FILE: &str = "a815e54debec279188bf8d93ef345be72e97b810e7341d5fad5f9bf9fe457014";
const TS_HASH_WITH_VAULT: &str = "85f9b2d1b4e6f796989765ad19b4eb82ce6f177f3aaab3916c0c13f1f19f8d17";
