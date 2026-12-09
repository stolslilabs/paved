//! Purse component (#1181, A3; its own events since #1182, A4): the Cobbles ledger, in `Account`.
//! It holds the account slot of every player (`accounts`: its cobbles, one felt each; `Ledger`
//! port), the systems allowed to credit (`reporters`) and to spend (`spenders`) a player's cobbles,
//! and the credit and the spend themselves: the `Purse` port's owner (`paved::ports::purse`).
//!
//! The credit adds cobbles in one write (a claim, a Story star, a season's reward); the claim's own
//! event is its caller's (`CobblesClaimed`). The spend is `IPurse::spend_cobbles` (#639). The XP
//! shares the slot (`LevelComponent`, #1185): every write here keeps it.

#[starknet::component]
pub mod PurseComponent {
    use paved::level::curve::level_of;
    use paved::ports::access::AccessPort;
    use paved::purse::errors;
    use paved::purse::packing::PursePacking;
    use paved::systems::account::Purse;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};
    use starknet::{ContractAddress, get_caller_address, get_contract_address};

    #[storage]
    pub struct Storage {
        /// A player's cobbles (`paved::systems::account::Purse`).
        pub accounts: Map<felt252, Purse>,
        /// The systems allowed to spend a player's cobbles (`IPurse::spend_cobbles`); written by
        /// `set_spender`.
        pub spenders: Map<ContractAddress, bool>,
        /// The systems allowed to credit a player's cobbles (`IPurse::credit`) and the XP of PvP
        /// (`IAccountLevel::credit_xp`); written by `set_reporter`.
        pub reporters: Map<ContractAddress, bool>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        SpenderSet: SpenderSet,
        ReporterSet: ReporterSet,
        CobblesSpent: CobblesSpent,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct SpenderSet {
        #[key]
        pub spender: ContractAddress,
        pub allowed: bool,
    }

    /// A system allowed or revoked to credit cobbles (#1182).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct ReporterSet {
        #[key]
        pub reporter: ContractAddress,
        pub allowed: bool,
    }

    /// Cobbles spent for the player by an allowlisted spender, for `reason` (`'MATCH_NEXT'`: the
    /// matchmaker's "Next"); `balance` the player's cobbles after it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct CobblesSpent {
        #[key]
        pub player_id: felt252,
        pub spender: ContractAddress,
        pub reason: felt252,
        pub cobbles: u32,
        pub balance: u64,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Access: AccessPort<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// The account of `player_id` (the `Ledger` port's read).
        #[inline(always)]
        fn load_account(self: @ComponentState<TContractState>, player_id: felt252) -> Purse {
            self.accounts.read(player_id)
        }

        /// Writes the account of `player_id` (the `Ledger` port's write).
        #[inline(always)]
        fn save_account(
            ref self: ComponentState<TContractState>, player_id: felt252, account: Purse,
        ) {
            self.accounts.write(player_id, account);
        }

        /// Allows or revokes a spender, owner only. Emits `SpenderSet`.
        #[inline(always)]
        fn set_spender(
            ref self: ComponentState<TContractState>, spender: ContractAddress, allowed: bool,
        ) {
            Access::assert_owner(self.get_contract());
            self.spenders.write(spender, allowed);
            self.emit(SpenderSet { spender, allowed });
        }

        #[inline(always)]
        fn is_spender(self: @ComponentState<TContractState>, spender: ContractAddress) -> bool {
            self.spenders.read(spender)
        }

        /// Allows or revokes a reporter (a system that may credit), owner only. Emits
        /// `ReporterSet`.
        #[inline(always)]
        fn set_reporter(
            ref self: ComponentState<TContractState>, reporter: ContractAddress, allowed: bool,
        ) {
            Access::assert_owner(self.get_contract());
            self.reporters.write(reporter, allowed);
            self.emit(ReporterSet { reporter, allowed });
        }

        #[inline(always)]
        fn is_reporter(self: @ComponentState<TContractState>, reporter: ContractAddress) -> bool {
            self.reporters.read(reporter)
        }

        /// Reverts unless `caller` is an allowlisted reporter (the `Access` port's check).
        #[inline(always)]
        fn assert_reporter(self: @ComponentState<TContractState>, caller: ContractAddress) {
            assert(self.reporters.read(caller), errors::NOT_REPORTER);
        }

        /// Credits `player_id` `cobbles` in one write: the `Purse` port's credit, its caller
        /// checked by the host. Returns the cobbles after it.
        #[inline(always)]
        fn credit(
            ref self: ComponentState<TContractState>, player_id: felt252, cobbles: u32,
        ) -> u64 {
            let mut account = self.accounts.read(player_id);
            account.cobbles += cobbles.into();
            self.accounts.write(player_id, account);
            account.cobbles
        }

        /// Credits `player_id` `cobbles` if the level of its XP (`level::curve::level_of`, the
        /// same slot) is at least `level` (#1197): one read, one write. Its caller checked by the
        /// host. Returns the cobbles after it.
        fn credit_at_level(
            ref self: ComponentState<TContractState>, player_id: felt252, cobbles: u32, level: u16,
        ) -> u64 {
            let mut account = self.accounts.read(player_id);
            assert(level_of(account.xp) >= level, errors::LEVEL_TOO_LOW);
            account.cobbles += cobbles.into();
            self.accounts.write(player_id, account);
            account.cobbles
        }

        /// Spends `cobbles` (not 0) of `player_id`'s balance for `reason`, its caller checked by
        /// the host; reverts if the balance is short. Emits `CobblesSpent`; returns the balance
        /// after it.
        #[inline(always)]
        fn spend(
            ref self: ComponentState<TContractState>,
            player_id: felt252,
            cobbles: u32,
            reason: felt252,
        ) -> u64 {
            // [Check] Cobbles to spend, a balance that covers them
            assert(cobbles != 0, errors::INVALID_COBBLES);
            let mut account = self.accounts.read(player_id);
            assert(account.cobbles >= cobbles.into(), errors::NOT_ENOUGH_COBBLES);
            // [Effect] The cobbles spent
            account.cobbles -= cobbles.into();
            self.accounts.write(player_id, account);
            let spender = get_caller_address();
            self
                .emit(
                    CobblesSpent { player_id, spender, reason, cobbles, balance: account.cobbles },
                );
            account.cobbles
        }

        /// Spends `cobbles` (not 0) of `account`, the slot of `player_id` its caller read, in
        /// memory, for `reason` (the `Ledger` port's debit, #1186): the caller writes the slot
        /// once. Reverts if the balance is short; emits `CobblesSpent`, its spender this contract.
        #[inline(always)]
        fn debit(
            ref self: ComponentState<TContractState>,
            player_id: felt252,
            ref account: Purse,
            cobbles: u32,
            reason: felt252,
        ) {
            assert(cobbles != 0, errors::INVALID_COBBLES);
            assert(account.cobbles >= cobbles.into(), errors::NOT_ENOUGH_COBBLES);
            account.cobbles -= cobbles.into();
            let spender = get_contract_address();
            self
                .emit(
                    CobblesSpent { player_id, spender, reason, cobbles, balance: account.cobbles },
                );
        }

        /// `spend` from an allowlisted spender only (`IPurse::spend_cobbles`).
        #[inline(always)]
        fn spend_cobbles(
            ref self: ComponentState<TContractState>,
            player_id: felt252,
            cobbles: u32,
            reason: felt252,
        ) -> u64 {
            assert(self.spenders.read(get_caller_address()), errors::NOT_SPENDER);
            self.spend(player_id, cobbles, reason)
        }
    }
}
