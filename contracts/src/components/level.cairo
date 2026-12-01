//! Level component (#1181, A3): a player's XP and level (#641, `docs/architecture/xp-level.md`),
//! moved from `systems/setup.cairo` with no change of behaviour. The XP lives in the account slot
//! (`Ledger` port); the level is computed from it (`paved::level::curve`), never stored. A
//! Challenge game over and a Story star credit their XP in the same write as their other effects
//! (`MissionsComponent`); PvP credits it here (`credit_xp`, #643).
//!
//! No storage. Its events are `Setup`'s (emitted on the contract): its own `Event` is empty until
//! #1182 (A4).

#[starknet::component]
pub mod LevelComponent {
    use paved::level::curve::{MAX_CREDIT_XP, XP_ATTACK, XP_DEFENCE, level_floor, level_of};
    use paved::ports::access::AccessPort;
    use paved::ports::ledger::LedgerPort;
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
            let mut account = Ledger::account(@contract, player_id);
            let added = account.add_xp(xp);
            Ledger::set_account(ref contract, player_id, account);
            contract.emit(xp_gained(player_id, source, added, account.xp));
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
