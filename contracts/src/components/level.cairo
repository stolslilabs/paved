//! Level component (#1181, A3): a player's XP and level (#641, `docs/architecture/xp-level.md`),
//! in `Account`. The XP lives in the account slot (`Ledger` port); the level is computed from it
//! (`paved::level::curve`), never stored. A Challenge game over and a Story star credit their XP
//! through the `Purse` port with their other effects; PvP credits it here (`credit_xp`, #643).
//!
//! No storage, no event of its own: the XP's `XpGained` is the purse's (`Purse` port).

#[starknet::component]
pub mod LevelComponent {
    use paved::level::curve::{MAX_CREDIT_XP, XP_ATTACK, XP_DEFENCE, level_floor, level_of};
    use paved::ports::access::AccessPort;
    use paved::ports::ledger::LedgerPort;
    use paved::ports::purse::PursePort;
    use paved::purse::errors;
    use paved::systems::account::PlayerLevel;
    use starknet::get_caller_address;

    #[storage]
    pub struct Storage {}

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {}

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Access: AccessPort<TContractState>,
        impl Ledger: LedgerPort<TContractState>,
        impl Purse: PursePort<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// Credits `player_id` `xp` XP (1 to `MAX_CREDIT_XP`) for `source`, `XP_ATTACK` or
        /// `XP_DEFENCE`: an allowlisted reporter only. Emits `XpGained`.
        #[inline(always)]
        fn credit_xp(
            ref self: ComponentState<TContractState>, player_id: felt252, source: u8, xp: u32,
        ) {
            // [Check] Caller is a reporter, a PvP source, an amount
            let mut contract = self.get_contract_mut();
            Access::assert_reporter(@contract, get_caller_address());
            assert(source == XP_ATTACK || source == XP_DEFENCE, errors::INVALID_XP_SOURCE);
            assert(xp != 0 && xp <= MAX_CREDIT_XP, errors::INVALID_XP);
            // [Effect] The XP
            Purse::credit(ref contract, player_id, 0, xp, source);
        }

        /// The XP and level of a player; level 1 at 0 XP.
        #[inline(always)]
        fn player_level(self: @ComponentState<TContractState>, player_id: felt252) -> PlayerLevel {
            let xp = Ledger::account(self.get_contract(), player_id).xp;
            let level = level_of(xp);
            PlayerLevel {
                xp,
                level,
                floor: level_floor(level).try_into().unwrap(),
                next: level_floor(level + 1).try_into().unwrap(),
            }
        }
    }
}
