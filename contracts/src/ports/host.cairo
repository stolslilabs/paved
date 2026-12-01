//! The `Host` port (#1181, A3): the contract that hosts a component, for the components `Setup`
//! assembles by hand.
//!
//! `component!` would add a variant for each component's own `Event` to the contract's event enum,
//! and so to its ABI. `Setup`'s ABI stays as it was until #1182 (A4), so its components are hosted
//! without the macro: each one's `host::Hosted` implements its `HasComponent` from this port, which
//! `Setup` implements locally (`HostLocal`). Their events are `Setup`'s, emitted on the contract.

pub trait HostPort<TContractState> {
    /// The state of the contract (its storage and events), as `component!`'s `get_contract` gives.
    fn contract() -> TContractState;
}
