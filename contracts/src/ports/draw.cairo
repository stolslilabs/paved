//! The `Draw` port (#1211, A7): a VRF word of the host's provider (`DrawableComponent`, one draw
//! per transaction), implemented locally by each host that draws (`DrawLocal`).

pub trait DrawPort<TContractState> {
    /// The word of draw `kind`, salted with `key` and `index` (`paved::vrf::draw_salt`).
    fn draw_random(ref self: TContractState, kind: felt252, key: felt252, index: u32) -> felt252;
}
