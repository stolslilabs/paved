//! Ration component (#1197, C5; `docs/architecture/expedition.md`, "On chain"): the week-long
//! boards fed day by day (`Voyage`'s Expedition and Masterpiece). It holds each week's bag, the
//! same for every board of the week, written by the week's first draw from its random word; a
//! board's hand is its feature's own felt, drawn by the pure `ration::rules::draw`.
//!
//! A day's cards (the Masterpiece, #1198): the same twelve for every board of the day, drawn as a
//! bag of no needs by the first open that needs them (`day_bag_of`).
//!
//! Storage, flat: `bags` (key `(kind, period)`, `ration::rules::bag`: 5 bits a card), `day_bags`
//! (key `(kind, period, day)`, the same packing). Events: `BagDrawn`, `DayBagDrawn`, the bag in
//! full, so the indexer and the client read it once.

#[starknet::component]
pub mod RationComponent {
    use core::poseidon::poseidon_hash_span;
    use paved::ration::rules::bag;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};

    #[storage]
    pub struct Storage {
        /// The bag of each event kind's period (`ration::rules::bag`), 0 until its first draw.
        pub bags: Map<(u8, u32), felt252>,
        /// The cards of each event kind's period's day, 0 until its first draw.
        pub day_bags: Map<(u8, u32, u8), felt252>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        BagDrawn: BagDrawn,
        DayBagDrawn: DayBagDrawn,
    }

    /// A period's bag drawn: its plan codes, 5 bits each from the low bits, in plan code order.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct BagDrawn {
        #[key]
        pub kind: u8,
        #[key]
        pub period: u32,
        pub bag: felt252,
    }

    /// A day's cards drawn: their plan codes, 5 bits each from the low bits, in plan code order.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct DayBagDrawn {
        #[key]
        pub kind: u8,
        #[key]
        pub period: u32,
        #[key]
        pub day: u8,
        pub bag: felt252,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState, +HasComponent<TContractState>,
    > of InternalTrait<TContractState> {
        /// The bag of `kind`'s `period`: one read, and on the period's first draw the bag of `size`
        /// cards (`needs` among them) from the seed `Poseidon(kind, period, word)`, written once.
        fn bag_of(
            ref self: ComponentState<TContractState>,
            kind: u8,
            period: u32,
            word: felt252,
            needs: Span<u8>,
            size: u8,
        ) -> felt252 {
            let stored = self.bags.read((kind, period));
            if stored != 0 {
                return stored;
            }
            let seed = poseidon_hash_span(array![kind.into(), period.into(), word].span());
            let drawn = bag(seed, needs, size);
            self.bags.write((kind, period), drawn);
            self.emit(BagDrawn { kind, period, bag: drawn });
            drawn
        }

        /// The cards of `kind`'s `period`'s `day`: one read, and on the day's first draw the bag
        /// of `size` cards of the simple deck (no needs) from the seed `Poseidon(kind, period,
        /// day, word)`, written once.
        fn day_bag_of(
            ref self: ComponentState<TContractState>,
            kind: u8,
            period: u32,
            day: u8,
            word: felt252,
            size: u8,
        ) -> felt252 {
            let stored = self.day_bags.read((kind, period, day));
            if stored != 0 {
                return stored;
            }
            let seed = poseidon_hash_span(
                array![kind.into(), period.into(), day.into(), word].span(),
            );
            let drawn = bag(seed, array![].span(), size);
            self.day_bags.write((kind, period, day), drawn);
            self.emit(DayBagDrawn { kind, period, day, bag: drawn });
            drawn
        }
    }
}
