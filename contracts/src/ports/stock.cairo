//! The `Stock` port (#1186, B2; `docs/architecture/contracts-v2.md`, section 3): the inventory, the
//! tiles a player holds, which `Account` owns (`StockComponent`). Its callers are the features of
//! `Account` that fill it (the founding, the chests of #1187 (B3), the shop of #1188 (B4)), so it
//! is local only: no remote side. Nothing removes a tile: a layout uses tiles, it does not spend
//! them. `Village` reads the inventory through `Estate` (`paved::ports::estate`).

pub trait StockPort<TContractState> {
    /// Adds `n` copies of `plan` (1 to `PLAN_COUNT`), the counter stopped at 4,095; reverts for a
    /// code that is not a plan. Returns the copies after it.
    fn add(ref self: TContractState, player_id: felt252, plan: u8, n: u16) -> u16;
    /// Adds one copy of each of the `count` plans packed in `plans` (a byte each, low first), one
    /// read and one write per page touched.
    fn add_plans(ref self: TContractState, player_id: felt252, plans: u64, count: u8);
    /// Whether the player holds at least `counts` (packed as the inventory, page by page; a missing
    /// page asks nothing).
    fn has_all(self: @TContractState, player_id: felt252, counts: Span<felt252>) -> bool;
    /// The inventory's pages (`paved::estate::inventory`).
    fn inventory(self: @TContractState, player_id: felt252) -> Span<felt252>;
}
