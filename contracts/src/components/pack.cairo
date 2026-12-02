//! Pack component (#1181, A3): the cobble packs (cobbles v1, part 2,
//! `docs/architecture/cobbles-v1.md`, 2), moved from `systems/setup.cairo` with no change of
//! behaviour. The owner sets a pack; the player buys it for itself: its price moves from the
//! player to `Economy` (`Economy` port), whose `sell` runs the game's split, and its cobbles are
//! credited to the account slot (`Ledger` port) in the same call.
//!
//! Storage: `packs`. In `Account` since #1182 (A4), with its own events.

#[starknet::component]
pub mod PackComponent {
    use core::num::traits::Zero;
    use paved::packs::packing::{MAX_PACK_ID, PackPacking};
    use paved::ports::access::AccessPort;
    use paved::ports::economy::EconomyPort;
    use paved::ports::ledger::LedgerPort;
    use paved::purse::errors;
    use paved::systems::account::Pack;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};
    use starknet::{ContractAddress, get_caller_address};

    #[storage]
    pub struct Storage {
        /// Cobbles v1, part 2 (appended, P-42). The packs (`paved::systems::account::Pack`);
        /// written by `set_pack`.
        pub packs: Map<u8, Pack>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        PackSet: PackSet,
        PackBought: PackBought,
    }

    /// A pack set by the owner (`active` false: not on sale).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct PackSet {
        #[key]
        pub pack_id: u8,
        pub cobbles: u32,
        pub price: u128,
        pub active: bool,
    }

    /// A pack bought by the player for itself: `price` in USDC base units, `referrer` the one that
    /// counted (zero when none did), `balance` the player's cobbles after it. `Economy` emits
    /// `Sold` in the same transaction.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct PackBought {
        #[key]
        pub player_id: felt252,
        pub pack_id: u8,
        pub cobbles: u32,
        pub price: u128,
        pub referrer: ContractAddress,
        pub balance: u64,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Access: AccessPort<TContractState>,
        impl Ledger: LedgerPort<TContractState>,
        impl Economy: EconomyPort<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// Sets a pack, owner only: `pack_id` 1 to 8, `cobbles` and `price` non-zero. Emits
        /// `PackSet`.
        #[inline(always)]
        fn set_pack(
            ref self: ComponentState<TContractState>,
            pack_id: u8,
            cobbles: u32,
            price: u128,
            active: bool,
        ) {
            // [Check] The owner, a pack id, cobbles and a price
            Access::assert_owner(self.get_contract());
            assert(pack_id != 0 && pack_id <= MAX_PACK_ID, errors::INVALID_PACK);
            assert(cobbles != 0 && price != 0, errors::INVALID_PACK);
            // [Effect] The pack
            self.packs.write(pack_id, Pack { cobbles, price, active });
            self.emit(PackSet { pack_id, cobbles, price, active });
        }

        /// The caller buys an active pack for itself. Emits `PackBought`.
        #[inline(always)]
        fn buy_pack(
            ref self: ComponentState<TContractState>,
            pack_id: u8,
            referrer: ContractAddress,
            min_out: u256,
        ) {
            let player = get_caller_address();
            let player_id: felt252 = player.into();
            // [Check] A pack on sale, the economy wired
            let pack = self.packs.read(pack_id);
            assert(pack.active, errors::NOT_ON_SALE);
            let mut contract = self.get_contract_mut();
            let economy = Economy::economy(@contract);
            assert(economy.is_non_zero(), errors::NO_ECONOMY);

            // [Effect] The cobbles
            let mut account = Ledger::account(@contract, player_id);
            account.cobbles += pack.cobbles.into();
            Ledger::set_account(ref contract, player_id, account);

            // [Interaction] The price, from the player straight to Economy (`Account` holds no USDC),
            // then the game's split (`Economy` port)
            let price: u256 = pack.price.into();
            let referrer = Economy::sell(ref contract, economy, player, price, referrer, min_out);
            self
                .emit(
                    PackBought {
                        player_id,
                        pack_id,
                        cobbles: pack.cobbles,
                        price: pack.price,
                        referrer,
                        balance: account.cobbles,
                    },
                );
        }

        #[inline(always)]
        fn pack(self: @ComponentState<TContractState>, pack_id: u8) -> Pack {
            self.packs.read(pack_id)
        }
    }
}
