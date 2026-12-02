//! Hall component (#1186, B2; `docs/architecture/village-v2.md`): the founding of a village, its
//! Town Hall and the layout slots bought, in `Account`. The Town Hall's level and the bought slots
//! sit in the purse's slot with the cobbles and the XP (`Ledger` port, local): an upgrade or a
//! slot's purchase reads that one slot, checks the player's level and balance in it, and writes it
//! once. The founding credits the starter layout's tiles to the inventory (`Stock` port, local).
//! The rules are `paved::estate::rules` and `paved::estate::starters`, as game-core's. No call to
//! another contract.
//!
//! No storage. Its events are flat in its host's event enum; a spend's own is the purse's
//! `CobblesSpent` (reasons `'TOWN_HALL'` and `'LAYOUT_SLOT'`).

#[starknet::component]
pub mod HallComponent {
    use paved::estate::errors;
    use paved::estate::rules::{
        HALL_LEVEL_TOO_LOW, HALL_MAX_LEVEL, HALL_PRICE_CHANGED, SLOT_NOT_A_SLOT, SLOT_OPEN,
        SLOT_PRICE_CHANGED, hall_bought, hall_byte, hall_level, layout_slot_refusal, slot_bit,
        town_hall_refusal, town_hall_slots,
    };
    use paved::estate::starters::{STARTER_TILES, starter_index, starter_plans};
    use paved::level::curve::level_of;
    use paved::ports::estate::Estate;
    use paved::ports::ledger::LedgerPort;
    use paved::ports::stock::StockPort;
    use paved::purse::errors as purse_errors;
    use starknet::get_caller_address;

    /// The `CobblesSpent` reasons the client reads.
    pub const REASON_TOWN_HALL: felt252 = 'TOWN_HALL';
    pub const REASON_LAYOUT_SLOT: felt252 = 'LAYOUT_SLOT';

    #[storage]
    pub struct Storage {}

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        Founded: Founded,
        TownHallUpgraded: TownHallUpgraded,
        LayoutSlotBought: LayoutSlotBought,
    }

    /// A village founded: its Town Hall at level 1, the 8 tiles of the starter layout `starter`
    /// (`paved::estate::starters`) added to the inventory. `Village` (#1189, B5) saves the layout.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct Founded {
        #[key]
        pub player_id: felt252,
        pub starter: u8,
    }

    /// The Town Hall raised to `level`; `slots` the village's slots at it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct TownHallUpgraded {
        #[key]
        pub player_id: felt252,
        pub level: u8,
        pub slots: u8,
    }

    /// A layout slot bought (1 or 2), open and empty.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct LayoutSlotBought {
        #[key]
        pub player_id: felt252,
        pub slot: u8,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Ledger: LedgerPort<TContractState>,
        impl Stock: StockPort<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// Founds the caller's village, once: the Town Hall at level 1, the starter layout's 8
        /// plans added to the inventory. Emits `Founded`.
        #[inline(always)]
        fn found(ref self: ComponentState<TContractState>) {
            let player_id: felt252 = get_caller_address().into();
            let mut contract = self.get_contract_mut();
            // [Check] Not founded yet
            let mut purse = Ledger::account(@contract, player_id);
            assert(hall_level(purse.estate) == 0, errors::FOUNDED);
            // [Effect] The Town Hall, the starter's tiles
            purse.estate = hall_byte(1, hall_bought(purse.estate));
            Ledger::set_account(ref contract, player_id, purse);
            let starter = starter_index(player_id);
            Stock::add_plans(ref contract, player_id, starter_plans(starter), STARTER_TILES);
            self.emit(Founded { player_id, starter });
        }

        /// Raises the caller's Town Hall one level at `confirmed_price`, the price the page showed:
        /// `townHallRefusal`'s checks in its order, then the Cobbles spent, in one read and one
        /// write of the purse's slot. Emits `CobblesSpent` and `TownHallUpgraded`.
        #[inline(always)]
        fn upgrade_town_hall(ref self: ComponentState<TContractState>, confirmed_price: u32) {
            let player_id: felt252 = get_caller_address().into();
            let mut contract = self.get_contract_mut();
            // [Check] A village, then the rules' refusals
            let mut purse = Ledger::account(@contract, player_id);
            let level = hall_level(purse.estate);
            assert(level != 0, errors::NOT_FOUNDED);
            let refusal = town_hall_refusal(
                level, level_of(purse.xp), confirmed_price, purse.cobbles,
            );
            assert(refusal != HALL_MAX_LEVEL, errors::MAX_LEVEL);
            assert(refusal != HALL_LEVEL_TOO_LOW, errors::LEVEL_TOO_LOW);
            assert(refusal != HALL_PRICE_CHANGED, errors::PRICE_CHANGED);
            assert(refusal == 0, purse_errors::NOT_ENOUGH_COBBLES);
            // [Effect] The Cobbles and the level, one write
            Ledger::debit(ref contract, player_id, ref purse, confirmed_price, REASON_TOWN_HALL);
            // The level in the low 4 bits: at most 10, it never carries into the slots
            purse.estate += 1;
            Ledger::set_account(ref contract, player_id, purse);
            let level = level + 1;
            self.emit(TownHallUpgraded { player_id, level, slots: town_hall_slots(level) });
        }

        /// Buys the caller's layout slot `slot` (1 or 2, in any order) at `confirmed_price`:
        /// `buySlotRefusal`'s checks in its order, then the Cobbles spent, in one read and one
        /// write of the purse's slot. Emits `CobblesSpent` and `LayoutSlotBought`.
        #[inline(always)]
        fn buy_layout_slot(
            ref self: ComponentState<TContractState>, slot: u8, confirmed_price: u32,
        ) {
            let player_id: felt252 = get_caller_address().into();
            let mut contract = self.get_contract_mut();
            // [Check] A village, then the rules' refusals
            let mut purse = Ledger::account(@contract, player_id);
            let level = hall_level(purse.estate);
            let bought = hall_bought(purse.estate);
            assert(level != 0, errors::NOT_FOUNDED);
            let refusal = layout_slot_refusal(bought, slot, confirmed_price, purse.cobbles);
            assert(refusal != SLOT_NOT_A_SLOT, errors::NOT_A_SLOT);
            assert(refusal != SLOT_OPEN, errors::SLOT_OPEN);
            assert(refusal != SLOT_PRICE_CHANGED, errors::PRICE_CHANGED);
            assert(refusal == 0, purse_errors::NOT_ENOUGH_COBBLES);
            // [Effect] The Cobbles and the slot, one write
            Ledger::debit(ref contract, player_id, ref purse, confirmed_price, REASON_LAYOUT_SLOT);
            purse.estate = hall_byte(level, bought | slot_bit(slot));
            Ledger::set_account(ref contract, player_id, purse);
            self.emit(LayoutSlotBought { player_id, slot });
        }

        /// The estate of `player_id` (the `Estate` port's read): the purse's slot and the
        /// inventory's pages.
        #[inline(always)]
        fn estate(self: @ComponentState<TContractState>, player_id: felt252) -> Estate {
            let contract = self.get_contract();
            let estate = Ledger::account(contract, player_id).estate;
            let level = hall_level(estate);
            Estate {
                level,
                slots: town_hall_slots(level),
                bought: if level == 0 {
                    0
                } else {
                    hall_bought(estate) | 1
                },
                inventory: Stock::inventory(contract, player_id),
            }
        }
    }
}
