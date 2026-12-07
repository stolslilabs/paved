//! The accounts as the chain knows them (`social.md` 5.3, `services.md` 4): the one use the social service has of the
//! node's RPC. A deployed account judges a signature itself (SRC-6's `is_valid_signature`), and an OpenZeppelin account
//! tells its key (`get_public_key`), read again at a session's renewal so that a rotated key ends the account's sessions.
//! The guilds' signed requests and invitations (S5, #1235) read the joining player's nonce from `Guild.membership`: the
//! indexer does not follow it (`cancel_signed` raises it with an event of its own, a membership change without one).

use std::future::Future;
use std::pin::Pin;
use std::time::Duration;

use paved_chain::Error;
use paved_chain::rpc::HttpRpc;
use paved_protocol::{Felt, Signature};
use serde_json::{Value, json};

/// An answer of the chain, `None` when no contract is at the address (an account not deployed yet).
pub type Answer<'a, T> = Pin<Box<dyn Future<Output = Result<Option<T>, Error>> + Send + 'a>>;

/// What the login asks of an account; the tests' fake answers as a deployed OpenZeppelin account would.
pub trait Accounts: Send + Sync {
    /// Whether the account at `account` takes `signature` over `hash`.
    fn is_valid_signature(&self, account: Felt, hash: Felt, signature: Signature) -> Answer<'_, bool>;
    /// The account's public key; 0 for an account that tells none (another class than OpenZeppelin's).
    fn public_key(&self, account: Felt) -> Answer<'_, Felt>;
    /// `player`'s nonce in the `Guild` contract at `guild` (`social.md` 6.3), the one their next request or invitation
    /// must name.
    fn guild_nonce(&self, guild: Felt, player: Felt) -> Answer<'_, u64>;
}

/// SRC-6's answer for a valid signature: the short string `'VALID'`.
const VALID: Felt = Felt::from_hex_unchecked("0x56414c4944");
/// JSON-RPC: no contract at the address.
const CONTRACT_NOT_FOUND: i64 = 20;
/// JSON-RPC: the call failed in the contract (an account without the entry point, or that panics on a bad signature).
const CONTRACT_ERROR: i64 = 40;
/// A login waits this long for the node at most.
const TIMEOUT: Duration = Duration::from_secs(10);

/// The node's accounts, through `starknet_call` on the latest block.
pub struct Rpc(HttpRpc);

impl Rpc {
    pub fn new(url: &str) -> Result<Rpc, String> {
        HttpRpc::new(url, TIMEOUT).map(Rpc)
    }

    /// The call's result; `Some(empty)` when the contract failed it.
    async fn call(&self, account: Felt, entry_point: &str, calldata: &[Felt]) -> Result<Option<Vec<Felt>>, Error> {
        let params = json!({
            "request": {
                "contract_address": account.to_hex_string(),
                "entry_point_selector": paved_chain::selector(entry_point),
                "calldata": calldata.iter().map(Felt::to_hex_string).collect::<Vec<_>>(),
            },
            "block_id": "latest",
        });
        match self.0.call("starknet_call", params).await {
            Err(Error::Rpc {
                code: CONTRACT_NOT_FOUND,
                ..
            }) => Ok(None),
            Err(Error::Rpc {
                code: CONTRACT_ERROR, ..
            }) => Ok(Some(Vec::new())),
            Err(e) => Err(e),
            Ok(result) => felts(&result)
                .map(Some)
                .ok_or_else(|| Error::BadAnswer("starknet_call: an answer that is not a list of felts".into())),
        }
    }
}

fn felts(result: &Value) -> Option<Vec<Felt>> {
    result
        .as_array()?
        .iter()
        .map(|v| v.as_str().and_then(|t| Felt::from_hex(t).ok()))
        .collect()
}

impl Accounts for Rpc {
    fn is_valid_signature(&self, account: Felt, hash: Felt, signature: Signature) -> Answer<'_, bool> {
        Box::pin(async move {
            let calldata = [hash, Felt::TWO, signature.r, signature.s];
            let answer = self.call(account, "is_valid_signature", &calldata).await?;
            Ok(answer.map(|result| result.first() == Some(&VALID)))
        })
    }

    fn public_key(&self, account: Felt) -> Answer<'_, Felt> {
        Box::pin(async move {
            let answer = self.call(account, "get_public_key", &[]).await?;
            Ok(answer.map(|result| result.first().copied().unwrap_or(Felt::ZERO)))
        })
    }

    fn guild_nonce(&self, guild: Felt, player: Felt) -> Answer<'_, u64> {
        Box::pin(async move {
            // `Member`'s fields: guild, rank, nonce, joined_at, last_kick_at, last_created_at.
            let Some(member) = self.call(guild, "membership", &[player]).await? else {
                return Ok(None);
            };
            let nonce = member.get(2).and_then(|n| u64::try_from(*n).ok());
            nonce
                .map(Some)
                .ok_or_else(|| Error::BadAnswer("Guild.membership: an answer with no nonce".into()))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::routing::post;

    /// A node answering each `starknet_call` by its entry point: the signature check `VALID`, the key 0x4e7; any other
    /// address has no contract.
    async fn node() -> String {
        let answer = |body: String| async move {
            let request: Value = serde_json::from_str(&body).unwrap();
            let call = &request["params"]["request"];
            let mut reply = if call["contract_address"] != "0xa11ce" {
                json!({ "error": { "code": 20, "message": "Contract not found" } })
            } else if call["entry_point_selector"] == paved_chain::selector("membership") {
                json!({ "result": ["0x7", "0x2", "0x5", "0x1", "0x0", "0x0"] })
            } else if call["entry_point_selector"] == paved_chain::selector("is_valid_signature") {
                assert_eq!(call["calldata"], json!(["0x123", "0x2", "0x1", "0x2"]));
                json!({ "result": ["0x56414c4944"] })
            } else {
                json!({ "result": ["0x4e7"] })
            };
            reply["jsonrpc"] = json!("2.0");
            reply["id"] = request["id"].clone();
            reply.to_string()
        };
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        tokio::spawn(async move { axum::serve(listener, axum::Router::new().route("/", post(answer))).await });
        url
    }

    #[tokio::test]
    async fn a_deployed_account_answers_and_an_undeployed_one_is_none() {
        let rpc = Rpc::new(&node().await).unwrap();
        let (alice, nobody) = (Felt::from(0xa11ceu32), Felt::from(0xb0bu32));
        let signature = Signature {
            r: Felt::ONE,
            s: Felt::TWO,
        };
        let hash = Felt::from(0x123u32);
        assert_eq!(rpc.is_valid_signature(alice, hash, signature).await, Ok(Some(true)));
        assert_eq!(rpc.public_key(alice).await, Ok(Some(Felt::from(0x4e7u32))));
        assert_eq!(rpc.is_valid_signature(nobody, hash, signature).await, Ok(None));
        assert_eq!(rpc.public_key(nobody).await, Ok(None));
        assert_eq!(rpc.guild_nonce(alice, nobody).await, Ok(Some(5)));
        assert_eq!(rpc.guild_nonce(nobody, alice).await, Ok(None));
    }
}
