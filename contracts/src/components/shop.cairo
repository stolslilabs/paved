//! Shop component (#1188, B4; `docs/architecture/village-rewards.md`, section 11): the daily tile
//! shop, in `Account`. The day's 3 offers are drawn from the day (`paved::shop::rules`, as
//! game-core's `rules/shop.ts`) by the day's first purchase, which stores them for everyone's
//! next ones (one felt that carries its day: a read costs less than the draw, by measure); the
//! offers a player bought that day sit in the purse's slot (`Purse::shop`, `Ledger` port, local)
//! with the Cobbles they cost: a purchase reads that one slot, checks and spends in it, and writes
//! it once, then adds the tile to the inventory (`Stock` port, local). No call to another contract.
//!
//! Storage: `day_offers`, one felt for every player. Its event is flat in its host's event enum;
//! the spend's own is the purse's `CobblesSpent` (reason `'SHOP_TILE'`).

#[starknet::component]
pub mod ShopComponent {
    use paved::ports::ledger::LedgerPort;
    use paved::ports::stock::StockPort;
    use paved::purse::errors as purse_errors;
    use paved::shop::errors;
    use paved::shop::rules::{
        DAY, SHOP_OFFERS, bought_on, day_offers, offer_at, offers, price, shop_field, slot_bit,
        stored_offers,
    };
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::{get_block_timestamp, get_caller_address};

    /// The `CobblesSpent` reason the client reads.
    pub const REASON_SHOP_TILE: felt252 = 'SHOP_TILE';

    #[storage]
    pub struct Storage {
        /// The offers of the day of the last purchase (`paved::shop::rules::day_offers`), written
        /// by the day's first purchase.
        pub day_offers: u64,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        TileBought: TileBought,
    }

    /// Offer `slot` of `day`'s shop bought: one copy of `plan` added to the inventory for `price`
    /// Cobbles.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct TileBought {
        #[key]
        pub player_id: felt252,
        pub day: u32,
        pub slot: u8,
        pub plan: u8,
        pub price: u32,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Ledger: LedgerPort<TContractState>,
        impl Stock: StockPort<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// Buys offer `slot` (0 to 2) of today's shop for the caller at `confirmed_price`, the
        /// price the page showed: the client's refusals in its order (`'Shop: closed'` for another
        /// day than today's, `'Shop: not a slot'`, `'Shop: price changed'`, `'Shop: bought'`,
        /// `'Setup: not enough cobbles'`), then the Cobbles spent and the offer marked in one write
        /// of the purse's slot, and the tile added to the inventory. Emits `CobblesSpent` and
        /// `TileBought`.
        #[inline(always)]
        fn buy_tile(
            ref self: ComponentState<TContractState>, day: u32, slot: u8, confirmed_price: u32,
        ) {
            let player_id: felt252 = get_caller_address().into();
            // [Check] Today's shop, an offer of it at its price, not bought yet
            let today = get_block_timestamp() / DAY;
            assert(day.into() == today, errors::CLOSED);
            assert(slot < SHOP_OFFERS, errors::NOT_A_SLOT);
            let drawn = match stored_offers(self.day_offers.read(), day) {
                Option::Some(drawn) => drawn,
                Option::None => {
                    // The day's first purchase: drawn once, stored for the day
                    let drawn = offers(day);
                    self.day_offers.write(day_offers(day, drawn));
                    drawn
                },
            };
            let plan = offer_at(drawn, slot);
            let cost = price(plan);
            assert(cost == confirmed_price, errors::PRICE_CHANGED);
            let mut contract = self.get_contract_mut();
            let mut purse = Ledger::account(@contract, player_id);
            let bought = bought_on(purse.shop, day);
            assert(bought & slot_bit(slot) == 0, errors::BOUGHT);
            assert(purse.cobbles >= cost.into(), purse_errors::NOT_ENOUGH_COBBLES);
            // [Effect] The Cobbles and the offer, one write; the tile
            Ledger::debit(ref contract, player_id, ref purse, cost, REASON_SHOP_TILE);
            purse.shop = shop_field(day, bought, slot);
            Ledger::set_account(ref contract, player_id, purse);
            Stock::add(ref contract, player_id, plan, 1);
            self.emit(TileBought { player_id, day, slot, plan, price: cost });
        }

        /// The plans of `day`'s offers, a byte each, slot 0 in the low byte: drawn, any day.
        #[inline(always)]
        fn shop_offers(self: @ComponentState<TContractState>, day: u32) -> u32 {
            offers(day)
        }
    }
}
