//! Purse component (#1181, A3; its own events since #1182, A4): the Cobbles ledger, in `Account`.
//! It holds the account slot of every player (`accounts`: cobbles and XP, one felt each; `Ledger`
//! port), the systems allowed to credit (`reporters`) and to spend (`spenders`) a player's cobbles,
//! and the credit and the spend themselves: the `Purse` port's owner (`paved::ports::purse`).
//!
//! The credit adds cobbles and XP in one write (a claim, a report's XP, a Story star, a season's
//! reward); the claim's own event is its caller's (`CobblesClaimed`), the XP's is here
//! (`XpGained`). The spend is `IPurse::spend_cobbles` (#639).

#[starknet::component]
pub mod PurseComponent {
    use paved::level::curve::level_of;
    use paved::ports::access::AccessPort;
    use paved::purse::errors;
    use paved::purse::packing::{PursePacking, PurseTrait};
    use paved::systems::account::Purse;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};
    use starknet::{ContractAddress, get_caller_address};

    #[storage]
    pub struct Storage {
        /// A player's cobbles and XP (`paved::systems::account::Purse`).
        pub accounts: Map<felt252, Purse>,
        /// The systems allowed to spend a player's cobbles (`IPurse::spend_cobbles`); written by
        /// `set_spender`.
        pub spenders: Map<ContractAddress, bool>,
        /// The systems allowed to credit a player's cobbles and XP (`IPurse::credit`,
        /// `IAccountLevel::credit_xp`); written by `set_reporter`.
        pub reporters: Map<ContractAddress, bool>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        SpenderSet: SpenderSet,
        ReporterSet: ReporterSet,
        CobblesSpent: CobblesSpent,
        XpGained: XpGained,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct SpenderSet {
        #[key]
        pub spender: ContractAddress,
        pub allowed: bool,
    }

    /// A system allowed or revoked to credit cobbles and XP (#1182).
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

    /// XP credited to a player (#641): `source` 1 a Challenge game over, 2 Story stars (one event
    /// per `credit_story`), 3 a PvP attack, 4 a PvP defence; `xp` the XP added (0 at the
    /// ceiling), `total` and `level` the player's after it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct XpGained {
        #[key]
        pub player_id: felt252,
        pub source: u8,
        pub xp: u32,
        pub total: u32,
        pub level: u16,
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

        /// Credits `player_id` `cobbles` and `xp` XP from `source`, in one write: the `Purse`
        /// port's credit, its caller checked by the host. Emits `XpGained` when `xp` is not 0;
        /// returns the cobbles after it.
        #[inline(always)]
        fn credit(
            ref self: ComponentState<TContractState>,
            player_id: felt252,
            cobbles: u32,
            xp: u32,
            source: u8,
        ) -> u64 {
            let mut account = self.accounts.read(player_id);
            account.cobbles += cobbles.into();
            if xp != 0 {
                let added = account.add_xp(xp);
                self.emit(xp_gained(player_id, source, added, account.xp));
            }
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

    /// The `XpGained` of a credit: `xp` added, `total` the player's XP after it.
    pub fn xp_gained(player_id: felt252, source: u8, xp: u32, total: u32) -> XpGained {
        XpGained { player_id, source, xp, total, level: level_of(total) }
    }
}
