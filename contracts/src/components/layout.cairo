//! Layout component (#1189, B5; `docs/architecture/village-v2.md`, sections 6 to 9): a player's
//! village layouts round the Town Hall, saved in three slots and scored, one of them active (the
//! one attackers face). The rules are `paved::village::rules` (game-core's `rules/free-village.ts`
//! and `rules/layout-slots.ts`), the packing `paved::village::packing`.
//!
//! Its ports: `Estate` (the Town Hall's slots, the slots bought, the inventory: `Account`'s, one
//! read per save), `Replay` (the engine lays a layout and scores it: one library call per save)
//! and `Access` (the owner, for the wiring). An activation reads nothing outside: the inventory
//! and the slots bought only grow and the Town Hall never goes down, so a layout saved stays
//! valid.
//!
//! Storage, flat (a new contract): `estate` (the address of the `Estate` port's owner), `heads`
//! (a saved layout's head, `village::packing::LayoutHead`, key `(player_id, slot)`), `tiles` (its
//! packed tiles as sent, key `(player_id, slot, felt)`), `actives` (the active slot, key
//! `player_id`; 0 until an activation), `saved` (a layout with a tile ever saved, the tutorial's
//! fact, #1191). Saving over a slot rewrites its head and its felts; the felts past a shorter
//! layout's are left, never read (the head counts the tiles).

#[starknet::component]
pub mod LayoutComponent {
    use core::num::traits::Zero;
    use paved::estate::rules::{LAYOUT_SLOTS, slot_bit};
    use paved::ports::access::AccessPort;
    use paved::ports::estate::EstatePort;
    use paved::ports::facts::FACT_LAYOUT_SAVED;
    use paved::ports::replay::ReplayPort;
    use paved::systems::village::Layout;
    use paved::village::errors;
    use paved::village::packing::{LayoutHead, PER_FELT, decode, pack_head, unpack_head};
    use paved::village::rules::{NONE, board, error_of, moves, refusal};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_caller_address};

    #[storage]
    pub struct Storage {
        /// The `Estate` port's owner (`Account`); written by the constructor and `set_estate`.
        pub estate: ContractAddress,
        /// A saved layout's head (key `(player_id, slot)`, `pack_head`); 0: none saved.
        pub heads: Map<(felt252, u8), felt252>,
        /// A saved layout's tiles, nine a felt as sent (key `(player_id, slot, felt)`).
        pub tiles: Map<(felt252, u8, u8), felt252>,
        /// The active slot (key `player_id`).
        pub actives: Map<felt252, u8>,
        /// Whether the player ever saved a layout with a tile (#1191, the tutorial's step 1):
        /// written by the first such save, never cleared, so a layout emptied later keeps it.
        pub saved: Map<felt252, bool>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        EstateSet: EstateSet,
        LayoutSaved: LayoutSaved,
        LayoutActivated: LayoutActivated,
    }

    /// The `Estate` port's owner set (`Account`).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct EstateSet {
        pub estate: ContractAddress,
    }

    /// A layout saved into `slot`: its tiles (the Town Hall left out), the Town Hall's slots, its
    /// score, and its tiles packed as sent (`village::packing`). `active`: the slot is the active
    /// one, so attackers face it from now on.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct LayoutSaved {
        #[key]
        pub player_id: felt252,
        pub slot: u8,
        pub tiles: u8,
        pub slots: u8,
        pub score: u32,
        pub active: bool,
        pub packed: Span<felt252>,
    }

    /// `slot` made the active one.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct LayoutActivated {
        #[key]
        pub player_id: felt252,
        pub slot: u8,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Access: AccessPort<TContractState>,
        impl Estates: EstatePort<TContractState>,
        impl Replay: ReplayPort<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// The constructor's: the `Estate` port's owner, never zero.
        fn initialize(ref self: ComponentState<TContractState>, estate: ContractAddress) {
            assert(estate.is_non_zero(), errors::ZERO_ADDRESS);
            self.estate.write(estate);
        }

        /// Sets the `Estate` port's owner: the owner only, never zero.
        fn set_estate(ref self: ComponentState<TContractState>, estate: ContractAddress) {
            Access::assert_owner(self.get_contract());
            assert(estate.is_non_zero(), errors::ZERO_ADDRESS);
            self.estate.write(estate);
            self.emit(EstateSet { estate });
        }

        /// Saves the caller's layout `packed` into `slot`: the slot (`'Village: not a slot'`), the
        /// packing (`village::packing::decode`), then one read of the estate (founded, the slot
        /// open, the slots and the inventory), the layout's refusal (`village::rules::refusal`),
        /// and the engine's lay, which checks the edges and gives the score. Returns the score.
        fn save(ref self: ComponentState<TContractState>, slot: u8, packed: Span<felt252>) -> u32 {
            let player_id: felt252 = get_caller_address().into();
            // [Check] The slot, the packing
            assert(slot < LAYOUT_SLOTS, errors::NOT_A_SLOT);
            let tiles = decode(packed);
            // [Interaction] The estate, the one call
            let estate = Estates::estate(self.get_contract(), player_id);
            // [Check] Founded, the slot open, the layout
            assert(estate.level != 0, errors::NOT_FOUNDED);
            assert(estate.bought & slot_bit(slot) != 0, errors::SLOT_LOCKED);
            let refused = refusal(tiles.span(), estate.slots, estate.inventory);
            assert(refused == NONE, error_of(refused));
            // [Effect] Laid by the engine in the canonical order (the Town Hall alone scores 0)
            let count = tiles.len();
            let score = if count == 0 {
                0
            } else {
                let mut contract = self.get_contract_mut();
                Replay::replay(ref contract, board(player_id, count), moves(tiles.span()).span())
                    .score
            };
            // [Effect] The head and the tiles
            let head = LayoutHead { tiles: count.try_into().unwrap(), slots: estate.slots, score };
            self.heads.write((player_id, slot), pack_head(head));
            let mut index: u8 = 0;
            for felt in packed {
                self.tiles.write((player_id, slot, index), *felt);
                index += 1;
            }
            // [Effect] The tutorial's fact, once in a life
            if count != 0 && !self.saved.read(player_id) {
                self.saved.write(player_id, true);
            }
            let active = self.actives.read(player_id) == slot;
            self
                .emit(
                    LayoutSaved {
                        player_id,
                        slot,
                        tiles: head.tiles,
                        slots: head.slots,
                        score,
                        active,
                        packed,
                    },
                );
            score
        }

        /// Makes the caller's `slot` the active one: a slot (`'Village: not a slot'`) with a layout
        /// saved (`'Village: slot empty'`). Nothing else can have gone stale since the save.
        fn activate(ref self: ComponentState<TContractState>, slot: u8) {
            let player_id: felt252 = get_caller_address().into();
            assert(slot < LAYOUT_SLOTS, errors::NOT_A_SLOT);
            assert(self.heads.read((player_id, slot)) != 0, errors::SLOT_EMPTY);
            self.actives.write(player_id, slot);
            self.emit(LayoutActivated { player_id, slot });
        }

        /// The layout of `player_id` in `slot` (empty: none saved, or not a slot).
        fn layout_of(
            self: @ComponentState<TContractState>, player_id: felt252, slot: u8,
        ) -> Layout {
            if slot >= LAYOUT_SLOTS {
                return Layout { slot, tiles: 0, slots: 0, score: 0, packed: array![].span() };
            }
            let head = unpack_head(self.heads.read((player_id, slot)));
            let mut packed: Array<felt252> = array![];
            let felts: u32 = (head.tiles.into() + PER_FELT - 1) / PER_FELT;
            let mut index: u8 = 0;
            while index.into() != felts {
                packed.append(self.tiles.read((player_id, slot, index)));
                index += 1;
            }
            Layout {
                slot,
                tiles: head.tiles,
                slots: head.slots,
                score: head.score,
                packed: packed.span(),
            }
        }

        /// The active layout of `player_id`: what an attack faces (empty: none saved there).
        fn active_of(self: @ComponentState<TContractState>, player_id: felt252) -> Layout {
            self.layout_of(player_id, self.actives.read(player_id))
        }

        /// The tutorial's facts held here (#1191, `IFacts`): `FACT_LAYOUT_SAVED` once the player
        /// has saved a layout with a tile placed, whatever its slots hold now. One read.
        fn facts(self: @ComponentState<TContractState>, player_id: felt252) -> u32 {
            if self.saved.read(player_id) {
                FACT_LAYOUT_SAVED
            } else {
                0
            }
        }
    }
}
