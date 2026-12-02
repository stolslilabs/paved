//! Level component (#1181, A3): a player's level (#641, `docs/architecture/xp-level.md`), in
//! `Account`. The XP is `Missions`' (its record, where a game over and a Story star add it in the
//! write they make anyway, #1182): the level reads it through the `Experience` port and is computed
//! from it (`paved::level::curve`), never stored. PvP credits its XP here (`credit_xp`, #643).
//!
//! No storage, no event of its own: `XpGained` is `Missions`'.

#[starknet::component]
pub mod LevelComponent {
    use paved::level::curve::{MAX_CREDIT_XP, XP_ATTACK, XP_DEFENCE, level_floor, level_of};
    use paved::ports::access::AccessPort;
    use paved::ports::experience::ExperiencePort;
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
        impl Experience: ExperiencePort<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// Credits `player_id` `xp` XP (1 to `MAX_CREDIT_XP`) for `source`, `XP_ATTACK` or
        /// `XP_DEFENCE`: an allowlisted reporter only. `XpGained` is emitted where the XP is.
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
            Experience::add_xp(ref contract, player_id, xp, source);
        }

        /// The XP and level of a player; level 1 at 0 XP.
        #[inline(always)]
        fn player_level(self: @ComponentState<TContractState>, player_id: felt252) -> PlayerLevel {
            let xp = Experience::xp(self.get_contract(), player_id);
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
