//! Stock component (#1186, B2; `docs/architecture/village-v2.md`): the inventory, the tiles a
//! player holds, in `Account`. One felt per page of `PER_PAGE` counters
//! (`paved::estate::inventory`), key `(player_id, page)`: 19 plans are one page. The `Stock` port's
//! owner (`paved::ports::stock`): the founding (`HallComponent`), the chests (#1187, B3) and the
//! shop (#1188, B4) add; nothing removes. Its callers emit what the tiles are for.
//!
//! No events of its own.

#[starknet::component]
pub mod StockComponent {
    use paved::estate::errors;
    use paved::estate::inventory::{self, PAGES};
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};

    #[storage]
    pub struct Storage {
        /// A player's inventory, page by page (`paved::estate::inventory`).
        pub stock: Map<(felt252, u8), felt252>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {}

    #[generate_trait]
    pub impl InternalImpl<
        TContractState, +HasComponent<TContractState>, +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// Adds `n` copies of `plan`, stopped at `COUNT_MAX`: one read and one write of its page.
        /// Returns the copies after it.
        #[inline(always)]
        fn add(
            ref self: ComponentState<TContractState>, player_id: felt252, plan: u8, n: u16,
        ) -> u16 {
            let (page, field) = inventory::locate(plan).expect(errors::INVALID_PLAN);
            let held = inventory::add(
                self.stock.read((player_id, page)), inventory::copies(n, field),
            );
            self.stock.write((player_id, page), held);
            inventory::count_at(held, field)
        }

        /// Adds one copy of each of the `count` plans packed in `plans` (a byte each): one read and
        /// one write per page touched.
        #[inline(always)]
        fn add_plans(
            ref self: ComponentState<TContractState>, player_id: felt252, plans: u64, count: u8,
        ) {
            let mut page: u8 = 0;
            while page != PAGES {
                let added = inventory::plans_in_page(plans, count, page);
                if added != 0 {
                    let held = inventory::add(self.stock.read((player_id, page)), added);
                    self.stock.write((player_id, page), held);
                }
                page += 1;
            }
        }

        /// Whether the player holds at least `counts`, page by page (a page not given asks
        /// nothing; a page past `PAGES` asks a plan that does not exist and is refused unless 0).
        #[inline(always)]
        fn has_all(
            self: @ComponentState<TContractState>, player_id: felt252, counts: Span<felt252>,
        ) -> bool {
            let mut page: u8 = 0;
            let mut held = true;
            for asked in counts {
                let asked = *asked;
                if asked != 0 {
                    let stored = if page < PAGES {
                        self.stock.read((player_id, page))
                    } else {
                        0
                    };
                    if !inventory::has_all(stored, asked) {
                        held = false;
                        break;
                    }
                }
                page += 1;
            }
            held
        }

        /// The inventory's `PAGES` pages.
        #[inline(always)]
        fn inventory(self: @ComponentState<TContractState>, player_id: felt252) -> Span<felt252> {
            let mut pages: Array<felt252> = array![];
            let mut page: u8 = 0;
            while page != PAGES {
                pages.append(self.stock.read((player_id, page)));
                page += 1;
            }
            pages.span()
        }
    }
}
