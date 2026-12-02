//! Level component (#1181, A3): a player's XP and level (#641, `docs/architecture/xp-level.md`),
//! moved from `systems/setup.cairo` with no change of behaviour. The XP lives in the account slot
//! (`Ledger` port); the level is computed from it (`paved::level::curve`), never stored. A
//! Story star credits its XP in the same write as its cobbles (`MissionsComponent`); a game over
//! grants it here, through the `Spoils` port's remote side (`grant`, #1185). The XP stops at
//! `XP_CAP`, and the level at `LEVEL_CAP`.
//!
//! No storage. Its events are `Setup`'s (emitted on the contract): its own `Event` is empty until
//! #1182 (A4).

#[starknet::component]
pub mod LevelComponent {
    use paved::level::curve::{LEVEL_CAP, MAX_GRANT_XP, XP_ATTACK, XP_STORY, level_floor, level_of};
    use paved::ports::access::AccessPort;
    use paved::ports::ledger::LedgerPort;
    use paved::ports::spoils::Spoils;
    use paved::purse::packing::AccountTrait;
    use paved::systems::setup::PlayerLevel;
    use paved::systems::setup::Setup::{Event as SetupEvent, XpGained, errors};
    use starknet::event::EventEmitter;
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
        +EventEmitter<TContractState, SetupEvent>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// Grants `player_id` the spoils of one game over (`paved::ports::spoils`): an allowlisted
        /// reporter only, from a source that gives XP, at most `MAX_GRANT_XP`. The chest and the
        /// cobbles are refused until #1187 (B3) and #1192 (B8) read them. The XP is stopped at
        /// `XP_CAP`; `XpGained` carries what was kept. A grant of 0 XP changes nothing.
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
            if spoils.xp == 0 {
                return;
            }
            // [Effect] The XP, written only when some is kept
            let mut account = Ledger::account(@contract, player_id);
            let kept = account.add_xp(spoils.xp);
            if kept != 0 {
                Ledger::set_account(ref contract, player_id, account);
            }
            contract.emit(xp_gained(player_id, spoils.source, kept, account.xp));
        }

        /// The XP and level of a player; level 1 at 0 XP.
        #[inline(always)]
        fn player_level(self: @ComponentState<TContractState>, player_id: felt252) -> PlayerLevel {
            let xp = Ledger::account(self.get_contract(), player_id).xp;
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

    /// The `XpGained` of a credit: `xp` added, `total` the player's XP after it.
    pub fn xp_gained(player_id: felt252, source: u8, xp: u32, total: u32) -> XpGained {
        XpGained { player_id, source, xp, total, level: level_of(total) }
    }
}

/// The hosting of `LevelComponent` without `component!` (#1181, A3; `paved::ports::host`): its
/// `HasComponent` from the `Host` port, so its empty `Event` stays out of the host's event enum and
/// ABI. A host embeds it with `impl LevelHosted = host::Hosted<ContractState>;`.
pub mod host {
    use paved::ports::host::HostPort;
    use super::LevelComponent::{ComponentState, Event, HasComponent, unsafe_new_component_state};

    pub impl Hosted<
        TContractState, impl Host: HostPort<TContractState>, +Drop<TContractState>,
    > of HasComponent<TContractState> {
        #[inline(always)]
        fn get_component(self: @TContractState) -> @ComponentState<TContractState> {
            @unsafe_new_component_state::<TContractState>()
        }

        #[inline(always)]
        fn get_component_mut(ref self: TContractState) -> ComponentState<TContractState> {
            unsafe_new_component_state::<TContractState>()
        }

        #[inline(always)]
        fn get_contract(self: @ComponentState<TContractState>) -> @TContractState {
            @Host::contract()
        }

        #[inline(always)]
        fn get_contract_mut(ref self: ComponentState<TContractState>) -> TContractState {
            Host::contract()
        }

        /// The component emits nothing of its own: its events are the host's.
        fn emit<S, impl IntoImp: Into<S, Event>>(
            ref self: ComponentState<TContractState>, event: S,
        ) {
            let _event: Event = IntoImp::into(event);
        }
    }
}
