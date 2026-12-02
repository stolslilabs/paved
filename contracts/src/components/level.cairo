//! Level component (#1181, A3): a player's level (#641, `docs/architecture/xp-level.md`), in
//! `Account`. The XP is `Missions`' (its record, where a game over and a Story star add it in the
//! write they make anyway, #1182): the level reads it through the `Experience` port and is computed
//! from it (`paved::level::curve`), never stored. A game over grants its XP here (`grant`, the
//! `Spoils` port's XP part, #1185); the XP stops at `XP_CAP`, the level at `LEVEL_CAP`.
//!
//! No storage, no event of its own: `XpGained` is `Missions`'.

#[starknet::component]
pub mod LevelComponent {
    use paved::level::curve::{LEVEL_CAP, MAX_GRANT_XP, XP_ATTACK, XP_STORY, level_floor, level_of};
    use paved::ports::access::AccessPort;
    use paved::ports::experience::ExperiencePort;
    use paved::ports::spoils::Spoils;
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
        /// Grants `player_id` the spoils of one game over (`paved::ports::spoils`, #1185): an
        /// allowlisted reporter only, from a source that gives XP, at most `MAX_GRANT_XP`. The
        /// chest and the cobbles are refused until #1187 (B3) and #1192 (B8) read them. A grant
        /// of 0 XP changes nothing and makes no call; otherwise the XP goes to its owner through
        /// the `Experience` port, stopped at `XP_CAP` there (its `XpGained` says what was kept).
        #[inline(always)]
        fn grant(ref self: ComponentState<TContractState>, player_id: felt252, spoils: Spoils) {
            // [Check] Caller is a reporter, a source, an amount, nothing B1 does not grant
            let mut contract = self.get_contract_mut();
            Access::assert_reporter(@contract, get_caller_address());
            assert(
                spoils.source == XP_ATTACK || spoils.source == XP_STORY, errors::INVALID_XP_SOURCE,
            );
            assert(spoils.xp <= MAX_GRANT_XP, errors::INVALID_XP);
            assert(spoils.chest == 0 && spoils.cobbles == 0, errors::SPOILS_UNSUPPORTED);
            // [Effect] The XP
            if spoils.xp != 0 {
                Experience::add_xp(ref contract, player_id, spoils.xp, spoils.source);
            }
        }

        /// The XP and level of a player; level 1 at 0 XP.
        #[inline(always)]
        fn player_level(self: @ComponentState<TContractState>, player_id: felt252) -> PlayerLevel {
            let xp = Experience::xp(self.get_contract(), player_id);
            let level = level_of(xp);
            let floor: u32 = level_floor(level).try_into().unwrap();
            let next = if level >= LEVEL_CAP {
                floor
            } else {
                level_floor(level + 1).try_into().unwrap()
            };
            PlayerLevel { xp, level, floor, next }
        }
    }
}
