//! Purse component (#1181, A3): the Cobbles ledger of `Setup`, moved from `systems/setup.cairo`
//! with no change of behaviour. It holds the account slot of every player (`accounts`: cobbles,
//! credits, lifetime counts, claimed achievements and XP, one felt each; `Ledger` port), the
//! systems allowed to spend a player's cobbles (`spenders`) and the spend itself
//! (`ISetupSpend::spend_cobbles`, #639).
//!
//! Storage, flat: `accounts` and `spenders`, the names `Setup` stored them under, so their
//! addresses do not move (`docs/architecture/upgrades.md`). Its events are `Setup`'s
//! (emitted on the contract): its own `Event` is empty until #1182 (A4).

#[starknet::component]
pub mod PurseComponent {
    use paved::ports::access::AccessPort;
    use paved::purse::packing::AccountPacking;
    use paved::systems::setup::Account;
    use paved::systems::setup::Setup::{CobblesSpent, Event as SetupEvent, SpenderSet, errors};
    use starknet::event::EventEmitter;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};
    use starknet::{ContractAddress, get_caller_address};

    #[storage]
    pub struct Storage {
        /// Cobbles v1 (P-61, appended, P-42). A player's cobbles, credits, lifetime counts,
        /// claimed achievements and XP (`paved::systems::setup::Account`).
        pub accounts: Map<felt252, Account>,
        /// #639 (appended, P-42). The systems allowed to spend a player's cobbles
        /// (`ISetupSpend`); written by `set_spender`.
        pub spenders: Map<ContractAddress, bool>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {}

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Access: AccessPort<TContractState>,
        +EventEmitter<TContractState, SetupEvent>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// The account of `player_id` (the `Ledger` port's read).
        #[inline(always)]
        fn load_account(self: @ComponentState<TContractState>, player_id: felt252) -> Account {
            self.accounts.read(player_id)
        }

        /// Writes the account of `player_id` (the `Ledger` port's write).
        #[inline(always)]
        fn save_account(
            ref self: ComponentState<TContractState>, player_id: felt252, account: Account,
        ) {
            self.accounts.write(player_id, account);
        }

        /// Allows or revokes a spender, owner only. Emits `SpenderSet`.
        #[inline(always)]
        fn set_spender(
            ref self: ComponentState<TContractState>, spender: ContractAddress, allowed: bool,
        ) {
            let mut contract = self.get_contract_mut();
            Access::assert_owner(@contract);
            self.spenders.write(spender, allowed);
            contract.emit(SpenderSet { spender, allowed });
        }

        #[inline(always)]
        fn is_spender(self: @ComponentState<TContractState>, spender: ContractAddress) -> bool {
            self.spenders.read(spender)
        }

        /// Spends `cobbles` (not 0) of `player_id`'s balance for `reason`, an allowlisted spender
        /// only; reverts if the balance is short. Emits `CobblesSpent`; returns the balance after
        /// it.
        #[inline(always)]
        fn spend_cobbles(
            ref self: ComponentState<TContractState>,
            player_id: felt252,
            cobbles: u32,
            reason: felt252,
        ) -> u64 {
            // [Check] An allowlisted spender, cobbles to spend, a balance that covers them
            let spender = get_caller_address();
            assert(self.spenders.read(spender), errors::NOT_SPENDER);
            assert(cobbles != 0, errors::INVALID_COBBLES);
            let mut account = self.accounts.read(player_id);
            assert(account.cobbles >= cobbles.into(), errors::NOT_ENOUGH_COBBLES);
            // [Effect] The cobbles spent
            account.cobbles -= cobbles.into();
            self.accounts.write(player_id, account);
            let mut contract = self.get_contract_mut();
            contract
                .emit(
                    CobblesSpent { player_id, spender, reason, cobbles, balance: account.cobbles },
                );
            account.cobbles
        }
    }
}

/// The hosting of `PurseComponent` without `component!` (#1181, A3; `paved::ports::host`): its
/// `HasComponent` from the `Host` port, so its empty `Event` stays out of the host's event enum and
/// ABI. A host embeds it with `impl PurseHosted = host::Hosted<ContractState>;`.
pub mod host {
    use paved::ports::host::HostPort;
    use super::PurseComponent::{ComponentState, Event, HasComponent, unsafe_new_component_state};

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
