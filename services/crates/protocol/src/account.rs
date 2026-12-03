//! The account side of a signature: the Stark ECDSA check against a public key, and the counterfactual address of an
//! OpenZeppelin account (`social.md` 5.3: a player whose account is not deployed yet signs in with its public key).

use serde::{Deserialize, Serialize};
use starknet_crypto::{Felt, pedersen_hash};

/// `@paved/chain`'s `LOCAL_ACCOUNT_CLASS_HASH`: the OpenZeppelin account a local key deploys, constructor `(public_key)`.
pub const OZ_ACCOUNT_CLASS_HASH: Felt =
    Felt::from_hex_unchecked("0x05b4b537eaa2399e3aa99c4e2e0208ebd6c71bc1467938cd52c798c601e43564");

/// A Stark ECDSA signature, as starknet.js's `{r, s}`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Signature {
    pub r: Felt,
    pub s: Felt,
}

/// Whether `signature` is `public_key`'s over `hash`. A key off the curve or a value out of range is a refusal.
pub fn verify(public_key: Felt, hash: Felt, signature: &Signature) -> bool {
    starknet_crypto::verify(&public_key, &hash, &signature.r, &signature.s).unwrap_or(false)
}

/// Pedersen over a list, then its length (`compute_hash_on_elements`).
fn pedersen_array(elements: &[Felt]) -> Felt {
    let folded = elements.iter().fold(Felt::ZERO, |acc, e| pedersen_hash(&acc, e));
    pedersen_hash(&folded, &Felt::from(elements.len()))
}

/// The address a deployment of `class_hash` gets: the prefix, the deployer, the salt, the class, the constructor's
/// calldata, modulo 2^251 - 256 (Starknet's `calculate_contract_address`).
pub fn contract_address(deployer: Felt, salt: Felt, class_hash: Felt, calldata: &[Felt]) -> Felt {
    let prefix = Felt::from_bytes_be_slice(b"STARKNET_CONTRACT_ADDRESS");
    let hash = pedersen_array(&[prefix, deployer, salt, class_hash, pedersen_array(calldata)]);
    // A felt is below 2 * (2^251 - 256): one subtraction at most.
    let bound = Felt::from(2u8).pow(251u32) - Felt::from(256u16);
    if hash >= bound { hash - bound } else { hash }
}

/// The counterfactual address of `public_key`'s OpenZeppelin account: the key as salt and as constructor argument, the
/// zero deployer (`accounts.md`, section 3; `@paved/chain`'s `localKey`).
pub fn account_address(public_key: Felt) -> Felt {
    contract_address(Felt::ZERO, public_key, OZ_ACCOUNT_CLASS_HASH, &[public_key])
}
