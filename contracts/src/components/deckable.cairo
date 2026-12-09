//! Deckable component: the deck of an attack (#1190, B6; `docs/architecture/pvp-attacks.md`,
//! section 4), in draw order, written once at the attack's start (`attack::rules::deck` orders it
//! from one random). A tile entering the attacker's view (the tile in hand and the next two) is
//! revealed by `TileDrawn`. It knows nothing of moves, boards or crowns: `AttacksComponent` keeps
//! the size and the moves played in the attack's slot.
//!
//! An attack is keyed by its attacker and its number (`id`), so a deck is never overwritten by the
//! attacker's next attack. Storage, flat: `deck_plans` (v1's `deck_states` and its bitmap went
//! with the draw per move, #1190).

#[starknet::component]
pub mod DeckableComponent {
    use starknet::ContractAddress;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};

    /// The plans of a deck held by one storage page, a byte each.
    pub const PAGE_PLANS: u32 = 31;

    #[storage]
    pub struct Storage {
        /// A deck's plans, `PAGE_PLANS` per page, a byte each, the first in the lowest byte (key
        /// `(attacker, id, page)`).
        pub deck_plans: Map<(ContractAddress, u32, u8), felt252>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        TileDrawn: TileDrawn,
    }

    /// The deck's tile `draw` (from 0) of attack `id` entered the attacker's view: its plan.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct TileDrawn {
        #[key]
        pub attacker: ContractAddress,
        pub id: u32,
        pub draw: u8,
        pub plan: u8,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState, +HasComponent<TContractState>,
    > of InternalTrait<TContractState> {
        /// Writes `plans` as the deck of attack `id`: one write per page.
        fn load(
            ref self: ComponentState<TContractState>,
            attacker: ContractAddress,
            id: u32,
            plans: Span<u8>,
        ) {
            let mut page: u8 = 0;
            let mut word: felt252 = 0;
            let mut unit: felt252 = 1;
            let mut index: u32 = 0;
            for plan in plans {
                word += (*plan).into() * unit;
                unit *= 0x100;
                index += 1;
                if index % PAGE_PLANS == 0 || index == plans.len() {
                    self.deck_plans.write((attacker, id, page), word);
                    page += 1;
                    word = 0;
                    unit = 1;
                }
            }
        }

        /// The plan of the deck's tile `index` (0 past the deck).
        fn plan_at(
            self: @ComponentState<TContractState>, attacker: ContractAddress, id: u32, index: u8,
        ) -> u8 {
            let page: u8 = (index.into() / PAGE_PLANS).try_into().unwrap();
            let word: u256 = self.deck_plans.read((attacker, id, page)).into();
            byte_at(word, index.into() % PAGE_PLANS)
        }

        /// The deck's tiles `from` to `to` (excluded), in order, from the pages they are on.
        fn plans(
            self: @ComponentState<TContractState>,
            attacker: ContractAddress,
            id: u32,
            from: u8,
            to: u8,
        ) -> Array<u8> {
            let mut plans: Array<u8> = array![];
            let mut index = from;
            while index < to {
                plans.append(self.plan_at(attacker, id, index));
                index += 1;
            }
            plans
        }

        /// Reveals the deck's tile `index` (its plan read): emits `TileDrawn`.
        fn reveal(
            ref self: ComponentState<TContractState>, attacker: ContractAddress, id: u32, index: u8,
        ) {
            let plan = self.plan_at(attacker, id, index);
            self.emit(TileDrawn { attacker, id, draw: index, plan });
        }

        /// Reveals the deck's tiles `from` to `to` (excluded), their page read once each.
        fn reveal_plans(
            ref self: ComponentState<TContractState>,
            attacker: ContractAddress,
            id: u32,
            plans: Span<u8>,
            from: u8,
            to: u8,
        ) {
            let mut index = from;
            while index < to {
                self.emit(TileDrawn { attacker, id, draw: index, plan: *plans.at(index.into()) });
                index += 1;
            }
        }
    }

    /// Byte `offset` of `word`, the first in the lowest byte.
    fn byte_at(word: u256, offset: u32) -> u8 {
        let mut word = word;
        let mut offset = offset;
        if offset >= 16 {
            word = word.high.into();
            offset -= 16;
        }
        let mut low = word.low;
        while offset != 0 {
            low /= 0x100;
            offset -= 1;
        }
        (low & 0xff).try_into().unwrap()
    }
}
