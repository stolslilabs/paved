//! The account side of a signature: the Stark ECDSA check against a public key, and the counterfactual address of an
//! OpenZeppelin account (`social.md` 5.3: a player whose account is not deployed yet signs in with its public key).
//! Written on `starknet-types-core`'s curve, as `starknet-crypto`'s `verify`: it handles public values only, so its
//! arithmetic need not be constant-time.

use serde::{Deserialize, Serialize};
use starknet_curve::curve_params::{ALPHA, BETA, EC_ORDER, GENERATOR};
use starknet_types_core::curve::{AffinePoint, ProjectivePoint};
use starknet_types_core::felt::{Felt, NonZeroFelt};
use starknet_types_core::hash::{Pedersen, StarkHash};

/// `@paved/chain`'s `LOCAL_ACCOUNT_CLASS_HASH`: the OpenZeppelin account a local key deploys, constructor `(public_key)`.
pub const OZ_ACCOUNT_CLASS_HASH: Felt =
    Felt::from_hex_unchecked("0x05b4b537eaa2399e3aa99c4e2e0208ebd6c71bc1467938cd52c798c601e43564");

/// A Stark ECDSA signature, as starknet.js's `{r, s}`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "ts", derive(ts_rs::TS))]
pub struct Signature {
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub r: Felt,
    #[cfg_attr(feature = "ts", ts(type = "string"))]
    pub s: Felt,
}

/// 2^251: the bound of a message hash, of `r` and of `s`'s inverse (`s` itself is bounded by the curve's order).
fn bound() -> Felt {
    Felt::from(2u8).pow(251u32)
}

/// Whether `signature` is `public_key`'s (the point's x) over `hash`. A key off the curve or a value out of range is a
/// refusal.
pub fn verify(public_key: Felt, hash: Felt, signature: &Signature) -> bool {
    let Signature { r, s } = *signature;
    let bound = bound();
    if hash >= bound || r == Felt::ZERO || r >= bound || s == Felt::ZERO || s >= EC_ORDER {
        return false;
    }
    let Some(y) = (public_key.square() * public_key + ALPHA * public_key + BETA).sqrt() else {
        return false;
    };
    let Ok(key) = AffinePoint::new(public_key, y) else {
        return false;
    };
    let order = NonZeroFelt::from_felt_unchecked(EC_ORDER);
    let Some(w) = s.mod_inverse(&order).filter(|w| *w != Felt::ZERO && *w < bound) else {
        return false;
    };
    let generator = ProjectivePoint::from_affine_unchecked(GENERATOR.x(), GENERATOR.y());
    let key = ProjectivePoint::from_affine_unchecked(key.x(), key.y());
    let zw_g = &generator * hash.mul_mod(&w, &order);
    let rw_q = &key * r.mul_mod(&w, &order);
    // The key's y is either root: the sum or the difference gives the point whose x is r.
    let x = |p: ProjectivePoint| p.to_affine().ok().map(|a| a.x());
    x(&zw_g + &rw_q) == Some(r) || x(&zw_g - &rw_q) == Some(r)
}

/// Pedersen over a list, then its length (`compute_hash_on_elements`).
fn pedersen_array(elements: &[Felt]) -> Felt {
    let folded = elements.iter().fold(Felt::ZERO, |acc, e| Pedersen::hash(&acc, e));
    Pedersen::hash(&folded, &Felt::from(elements.len()))
}

/// The address a deployment of `class_hash` gets: the prefix, the deployer, the salt, the class, the constructor's
/// calldata, modulo 2^251 - 256 (Starknet's `calculate_contract_address`).
pub fn contract_address(deployer: Felt, salt: Felt, class_hash: Felt, calldata: &[Felt]) -> Felt {
    let prefix = Felt::from_bytes_be_slice(b"STARKNET_CONTRACT_ADDRESS");
    let hash = pedersen_array(&[prefix, deployer, salt, class_hash, pedersen_array(calldata)]);
    // A felt is below 2 * (2^251 - 256): one subtraction at most.
    let bound = bound() - Felt::from(256u16);
    if hash >= bound { hash - bound } else { hash }
}

/// The counterfactual address of `public_key`'s OpenZeppelin account: the key as salt and as constructor argument, the
/// zero deployer (`accounts.md`, section 3; `@paved/chain`'s `localKey`).
pub fn account_address(public_key: Felt) -> Felt {
    contract_address(Felt::ZERO, public_key, OZ_ACCOUNT_CLASS_HASH, &[public_key])
}
