//! `contracts/deployments/<network>.json` (contracts/deployments/README.md): the addresses the indexer filters on, the
//! block it starts from, the chain id and the node's URL. Nothing else of the file is used.
//!
//! Required: Challenge, Account and Missions (#1182; a file from before it names the one `Setup` that held both, read as
//! both), and Economy (since E3: without it the paid games would be half indexed). Optional: Collection (E5b: without it
//! the mints are not read), Arena (#643: the attacks), Vault (D-31: the claims of its USDC), Avatar (PLAYER-RENAME: the
//! names set on chain), Guild (#1195: the guilds), Matchmaker (#1230: the crowns a guild asks for), Village (#1189: the
//! layouts), Trial (#1193: the seeded games), Tournament (#1194: the weekly knockout), Voyage (#1197: the Expedition), Masterpiece (#1198), Colossus (#1199). An
//! optional contract the file
//! names with a bad address is refused all the same. `"key_history": true` reads every account's key changes (#1230,
//! part 3), with no address: for a network whose accounts are the game's.

use std::fmt;
use std::path::Path;

use serde_json::Value;

use crate::canonical;

/// The addresses of the contracts read, canonical.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Addresses {
    pub challenge: String,
    pub account: String,
    pub missions: String,
    pub economy: String,
    pub collection: Option<String>,
    pub arena: Option<String>,
    pub vault: Option<String>,
    pub avatar: Option<String>,
    /// The guilds (#1195): read by this indexer only.
    pub guild: Option<String>,
    /// The crowns a guild's requirements read (#1230): read by this indexer only.
    pub matchmaker: Option<String>,
    /// The village's layouts (#1189): read by this indexer only.
    pub village: Option<String>,
    /// The seeded games (#1193): read by this indexer only.
    pub trial: Option<String>,
    /// The weekly Tournament (#1194): read by this indexer only.
    pub tournament: Option<String>,
    /// The week-long boards (#1197, the Expedition): read by this indexer only.
    pub voyage: Option<String>,
    /// The weekly Masterpiece (#1198): read by this indexer only.
    pub masterpiece: Option<String>,
    /// The weekly Colossus (#1199): read by this indexer only.
    pub colossus: Option<String>,
    /// Every account's `OwnerAdded` and `OwnerRemoved` (#1230, part 3): read by this indexer only.
    pub key_history: bool,
}

impl Addresses {
    /// The store's `meta` row `deployment`: the sha256 (hex) of the addresses given, canonical, joined by commas, in the
    /// order challenge, account, missions, economy, collection, arena, vault, avatar, guild, matchmaker, village, trial,
    /// tournament, voyage, masterpiece, colossus (as `deploymentHash` of the TypeScript store, which has none of the last
    /// eight, so a database keeps its hash across the port), then `key_history` when it is read.
    pub fn hash(&self) -> String {
        use sha2::Digest;
        let required = [&self.challenge, &self.account, &self.missions, &self.economy];
        let optional = [
            &self.collection,
            &self.arena,
            &self.vault,
            &self.avatar,
            &self.guild,
            &self.matchmaker,
            &self.village,
            &self.trial,
            &self.tournament,
            &self.voyage,
            &self.masterpiece,
            &self.colossus,
        ];
        let joined = required
            .into_iter()
            .chain(optional.into_iter().flatten())
            .cloned()
            .chain(self.key_history.then(|| "key_history".to_owned()))
            .collect::<Vec<_>>()
            .join(",");
        sha2::Sha256::digest(joined.as_bytes())
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Deployment {
    pub network: String,
    pub chain_id: String,
    pub rpc_url: Option<String>,
    /// The first block indexed: the block of the first deploy transaction.
    pub deployed_block: u64,
    pub addresses: Addresses,
}

/// What the deployment file lacks; it never says anything else of the file.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeploymentError(pub String);

impl fmt::Display for DeploymentError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for DeploymentError {}

fn refuse<T>(what: impl Into<String>) -> Result<T, DeploymentError> {
    Err(DeploymentError(what.into()))
}

/// The deployment of a parsed file.
pub fn parse_deployment(file: &Value) -> Result<Deployment, DeploymentError> {
    let Some(doc) = file.as_object() else {
        return refuse("the deployment file is not a JSON object");
    };
    let contracts = doc.get("contracts").and_then(Value::as_object);
    let named = |name: &str| contracts.is_some_and(|contracts| contracts.contains_key(name));
    let address = |name: &str| -> Result<String, DeploymentError> {
        let value = contracts
            .and_then(|contracts| contracts.get(name))
            .and_then(|contract| contract.get("address"));
        match value.and_then(Value::as_str).and_then(canonical) {
            Some(address) if address != "0x0" => Ok(address),
            _ => refuse(format!("the deployment file has no address for {name}")),
        }
    };
    let optional = |name: &str| if named(name) { address(name).map(Some) } else { Ok(None) };
    let Some(deployed_block) = doc.get("deployed_block").and_then(Value::as_u64) else {
        return refuse("the deployment file has no deployed_block");
    };
    let Some(chain_id) = doc.get("chain_id").and_then(Value::as_str).and_then(canonical) else {
        return refuse("the deployment file has no chain_id");
    };
    let challenge = address("Challenge")?;
    let (account, missions) = if !named("Account") && !named("Missions") && named("Setup") {
        (address("Setup")?, address("Setup")?)
    } else {
        (address("Account")?, address("Missions")?)
    };
    let addresses = Addresses {
        challenge,
        account,
        missions,
        economy: address("Economy")?,
        collection: optional("Collection")?,
        arena: optional("Arena")?,
        vault: optional("Vault")?,
        avatar: optional("Avatar")?,
        guild: optional("Guild")?,
        matchmaker: optional("Matchmaker")?,
        village: optional("Village")?,
        trial: optional("Trial")?,
        tournament: optional("Tournament")?,
        voyage: optional("Voyage")?,
        masterpiece: optional("Masterpiece")?,
        colossus: optional("Colossus")?,
        key_history: doc.get("key_history").and_then(Value::as_bool) == Some(true),
    };
    Ok(Deployment {
        network: doc
            .get("network")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string(),
        chain_id,
        rpc_url: doc.get("rpc_url").and_then(Value::as_str).map(str::to_string),
        deployed_block,
        addresses,
    })
}

pub fn read_deployment(path: &Path) -> Result<Deployment, DeploymentError> {
    let Ok(text) = std::fs::read_to_string(path) else {
        return refuse(format!("cannot read the deployment file {}", path.display()));
    };
    let Ok(file) = serde_json::from_str::<Value>(&text) else {
        return refuse("the deployment file is not JSON");
    };
    parse_deployment(&file)
}

/// The file's `rpc_url` as a default node: only on a local network (`devnet`), only at localhost.
pub fn default_rpc_url(deployment: &Deployment) -> Option<&str> {
    let url = deployment
        .rpc_url
        .as_deref()
        .filter(|_| deployment.network == "devnet")?;
    let rest = url.strip_prefix("http://").or_else(|| url.strip_prefix("https://"))?;
    let rest = ["127.0.0.1", "localhost", "[::1]"]
        .iter()
        .find_map(|host| rest.strip_prefix(host))?;
    let after_port = match rest.strip_prefix(':') {
        Some(port) => {
            let digits = port.bytes().take_while(u8::is_ascii_digit).count();
            if digits == 0 {
                return None;
            }
            &port[digits..]
        }
        None => rest,
    };
    (after_port.is_empty() || after_port.starts_with('/')).then_some(url)
}
