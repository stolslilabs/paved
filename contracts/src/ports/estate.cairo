//! The `Estate` port (#1186, B2; `docs/architecture/contracts-v2.md`, section 3): what `Village`
//! checks a layout against (#1189, B5), owned by `Account`: the Town Hall's level and slots, the
//! layout slots bought, the inventory. One view, one call: `Village` reads everything a save or an
//! activation checks at once (gas rule 7). A view: its caller is not checked.

/// A player's estate. `level` 0: no village founded; `slots` the tiles a layout may hold, the Town
/// Hall counted as one (`paved::estate::rules::town_hall_slots`); `bought` the layout slots open,
/// bit `i` slot `i` (slot 0 always); `inventory` its pages (`paved::estate::inventory`).
#[derive(Copy, Drop, Debug, PartialEq, Serde)]
pub struct Estate {
    pub level: u8,
    pub slots: u8,
    pub bought: u8,
    pub inventory: Span<felt252>,
}

/// What `Village` needs from `Account`.
pub trait EstatePort<TContractState> {
    fn estate(self: @TContractState, player_id: felt252) -> Estate;
}

/// The remote side: the view `Account` exposes for the port.
#[starknet::interface]
pub trait IEstate<TContractState> {
    /// The estate of `player_id`, in one call.
    fn estate(self: @TContractState, player_id: felt252) -> Estate;
}
