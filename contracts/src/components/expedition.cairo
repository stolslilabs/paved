//! Expedition component (#1197, C5; `docs/architecture/expedition.md`, "On chain"): the weekly
//! individual event, one board per player for a week, 6 tiles a day, four objectives, four tiers.
//! The rules are game-core's `expedition.ts`; the pure ones are `paved::expedition` and
//! `paved::ration::rules`.
//!
//! - **A board** is an engine game keyed by `(kind, period, player)` (`boards`, one felt,
//!   `expedition::packing::Board`): the camp and the week's landmarks written at its first open
//!   (`Replay`, one library call), every tile then given by the player from its hand and played as
//!   one replayed move (one library call: the move is the engine's, the board kept).
//! - **`open(period)`**: the first call of a day draws the rations due (`Draw`, one VRF word: the
//!   week's bag if it is the week's first draw, then the board's cards from the bag's cards still
//!   to come). The whole hand is in view, laid in any order: a move names its card.
//! - **`play`**: a card of the hand laid (on the map, next to the trail, matching what it touches:
//!   the engine's check) or discarded (50 points at most the total, bonuses included); then each
//!   objective's test, of constant cost on the move just made: a site reached by a side, a ring
//!   cell set, a structure closed through the site's tiles (read from the structure state only when
//!   the move scored). No call, no draw.
//! - **`claim(period)`** after the period's end: the tier of the stored total, paid through
//!   `PurseClaim` with the level asked in the same call (one call).
//!
//! The calendar is `SchedulableComponent`'s (kind `KIND_EXPEDITION`), the bags `RationComponent`'s,
//! both in the same contract. Storage, flat: `boards`. Events: `ExpeditionDrawn`,
//! `ExpeditionPlayed`, `ExpeditionClaimed`.

/// The kind of the Expedition's draws (`paved::vrf::draw_salt`), salted with the board's key and
/// the day.
pub const DRAW_KIND: felt252 = 'EXPEDITION';

#[starknet::component]
pub mod ExpeditionComponent {
    use core::poseidon::poseidon_hash_span;
    use paved::components::ration::RationComponent;
    use paved::components::ration::RationComponent::InternalTrait as RationTrait;
    use paved::components::schedulable::SchedulableComponent;
    use paved::components::schedulable::SchedulableComponent::InternalTrait as CalendarTrait;
    use paved::constants::CENTER;
    use paved::engine::{Board as EngineBoard, BoardTile, PLACED_ID, ReplayMove};
    use paved::expedition::maps::{
        CLOSE, ExpeditionMap, FOREST, OBJECTIVES, REACH, SURROUND, map_of, objective, season_of,
        site_of,
    };
    use paved::expedition::packing::{Board, BoardPacking};
    use paved::expedition::rules::{
        CLAIM_LEVEL, DISCARD_POINTS, RATION, bonus_of, errors, initial_surround, on_map, ring_bit,
        surround_shift, tier_of, written_at,
    };
    use paved::ports::draw::DrawPort;
    use paved::ports::purse::PurseClaimPort;
    use paved::ports::replay::ReplayPort;
    use paved::ration::rules::{bag_size, draw, held, plan_of};
    use paved::schedule::clock::{KIND_EXPEDITION, day_in_period, is_open, period_at};
    use paved::store::StoreImpl;
    use paved::structure::forest::scan;
    use paved::structure::owners::Tally;
    use paved::structure::record::{open_of, ref_of};
    use paved::structure::state::{Structures, StructuresTrait};
    use paved::structure::{oriented, tables};
    use paved::vrf::draw_salt;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};
    use starknet::{get_block_timestamp, get_caller_address};
    use super::DRAW_KIND;

    /// The camp: the usual starter, `RFFFRFCFR` facing South at the centre.
    const CAMP_PLAN: u8 = 9;
    const SOUTH: u8 = 3;
    /// The tile limit of a board: the camp and the week's 42 cards.
    const TILE_LIMIT: u16 = 43;

    #[storage]
    pub struct Storage {
        /// A player's board of a period (key `(kind, player_id, period)`, `expedition::packing`).
        pub boards: Map<(u8, felt252, u32), Board>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        ExpeditionDrawn: ExpeditionDrawn,
        ExpeditionPlayed: ExpeditionPlayed,
        ExpeditionClaimed: ExpeditionClaimed,
    }

    /// A day's draw of a board: its game, the day, the hand after it (bit `c` for card `c` of the
    /// week's bag), the cards it took and those a full hand lost.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct ExpeditionDrawn {
        #[key]
        pub player_id: felt252,
        #[key]
        pub period: u32,
        pub game_id: u32,
        pub day: u8,
        pub hand: u64,
        pub drawn: u8,
        pub lost: u8,
    }

    /// A card of the hand laid (`orientation` 1 to 4 at `(x, y)`) or discarded (`orientation`
    /// 0): its plan, the week's total after it and the objectives done (bit `i` for objective `i`).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct ExpeditionPlayed {
        #[key]
        pub player_id: felt252,
        #[key]
        pub period: u32,
        pub card: u8,
        pub plan: u8,
        pub orientation: u8,
        pub x: u32,
        pub y: u32,
        pub total: u32,
        pub done: u8,
    }

    /// A week's tier claimed: its rank (1 Scout to 4 Cartographer) and its Cobbles.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct ExpeditionClaimed {
        #[key]
        pub player_id: felt252,
        #[key]
        pub period: u32,
        pub tier: u8,
        pub cobbles: u32,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Replay: ReplayPort<TContractState>,
        impl Draw: DrawPort<TContractState>,
        impl Purse: PurseClaimPort<TContractState>,
        impl Rations: RationComponent::HasComponent<TContractState>,
        impl Calendar: SchedulableComponent::HasComponent<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// The caller's draw of today on its board of `period`, the current week: refused on a
        /// day drawn (`'Expedition: day drawn'`). The board is made at its first open (the camp
        /// and the week's landmarks written), the week's bag at the week's first draw. Returns the
        /// cards drawn and lost.
        fn open(ref self: ComponentState<TContractState>, period: u32) -> (u8, u8) {
            let player_id: felt252 = get_caller_address().into();
            let (current, day) = self.today();
            assert(current == period, errors::WRONG_PERIOD);
            // [Check] A day not drawn yet
            let key = (KIND_EXPEDITION, player_id, period);
            let mut board = self.boards.read(key);
            assert(day + 1 > board.hand.last, errors::DRAWN);
            // [Interaction] The day's word, salted with the board and the day
            let salt_key = poseidon_hash_span(array![period.into(), player_id].span());
            let mut contract = self.get_contract_mut();
            let word = Draw::draw_random(ref contract, DRAW_KIND, salt_key, day.into());
            // [Effect] The week's bag, at its first draw
            let map = map_of(season_of(period));
            let mut rations = get_dep_component_mut!(ref self, Rations);
            rations.bag_of(KIND_EXPEDITION, period, word, map.needs, bag_size(RATION));
            // [Effect] A new board: the camp and the landmarks written, by one replay of no move
            if board.game_id == 0 {
                let new = EngineBoard {
                    game_id: 0,
                    player_id,
                    tile_limit: TILE_LIMIT,
                    starter: BoardTile {
                        plan: CAMP_PLAN, orientation: SOUTH, x: CENTER, y: CENTER,
                    },
                    placed: map.tiles,
                    checked: false,
                    fits: false,
                    kept: true,
                };
                let mut contract = self.get_contract_mut();
                board.game_id = Replay::replay(ref contract, new, array![].span()).game_id;
                board.surround = initial_surround(@map);
            }
            // [Effect] The rations due, into the hand
            let (drawn, lost) = draw(RATION, ref board.hand, day, word);
            self.boards.write(key, board);
            self
                .emit(
                    ExpeditionDrawn {
                        player_id,
                        period,
                        game_id: board.game_id,
                        day,
                        hand: board.hand.hand,
                        drawn,
                        lost,
                    },
                );
            (drawn, lost)
        }

        /// Card `card` of the caller's hand, on its board of the current week, today drawn: laid
        /// with `orientation` (1 to 4) at `(x, y)`, or discarded (`orientation` 0). Returns the
        /// week's total after it.
        fn play(
            ref self: ComponentState<TContractState>, card: u8, orientation: u8, x: u32, y: u32,
        ) -> u32 {
            let player_id: felt252 = get_caller_address().into();
            let (period, day) = self.today();
            // [Check] A board, today drawn, the card in hand
            let key = (KIND_EXPEDITION, player_id, period);
            let mut board = self.boards.read(key);
            assert(board.game_id != 0, errors::NO_BOARD);
            assert(board.hand.last == day + 1, errors::DRAW_FIRST);
            let bit = held(board.hand, card);
            board.hand.hand = board.hand.hand - bit;
            let plan = plan_of(
                get_dep_component!(@self, Rations).bags.read((KIND_EXPEDITION, period)), card,
            );
            let map = map_of(season_of(period));
            if orientation == 0 {
                // [Effect] A discard: 50 points of the total at most; the engine takes its share
                let cost = if board.total < DISCARD_POINTS {
                    board.total
                } else {
                    DISCARD_POINTS
                };
                let mut contract = self.get_contract_mut();
                let replayed = Replay::replay(
                    ref contract,
                    on_board(board.game_id),
                    array![ReplayMove { plan, discard: true, orientation: 0, x: 0, y: 0 }].span(),
                );
                board.board = replayed.score;
                board.total -= cost;
            } else {
                // [Check] On the map, next to the trail
                assert(on_map(x, y), errors::OFF_MAP);
                assert(on_trail(board.game_id, @map, board.reached, x, y), errors::OFF_TRAIL);
                // [Effect] Laid by the engine: free, matching its neighbours, then assessed
                let mut contract = self.get_contract_mut();
                let replayed = Replay::replay(
                    ref contract,
                    on_board(board.game_id),
                    array![ReplayMove { plan, discard: false, orientation, x, y }].span(),
                );
                let gained = replayed.score - board.board;
                board.board = replayed.score;
                board.reached = board.reached | reached_by(@map, x, y);
                // [Effect] The objectives the move completed, each bonus once
                let fresh = assess(ref board, @map, x, y, gained, replayed.last_tile);
                board.total += gained + bonus_of(@map, fresh);
                board.done = board.done | fresh;
            }
            self.boards.write(key, board);
            self
                .emit(
                    ExpeditionPlayed {
                        player_id,
                        period,
                        card,
                        plan,
                        orientation,
                        x,
                        y,
                        total: board.total,
                        done: board.done,
                    },
                );
            board.total
        }

        /// The caller's tier of `period`, once the period is over (`'Expedition: week not over'`):
        /// the highest its total reaches, paid once with the claim's level asked, one call.
        /// Returns the Cobbles.
        fn claim(ref self: ComponentState<TContractState>, period: u32) -> u32 {
            let player_id: felt252 = get_caller_address().into();
            // [Check] The period over, a board not claimed, a tier reached
            let ends_at = get_dep_component!(@self, Calendar).ends_at(KIND_EXPEDITION, period);
            assert(get_block_timestamp() >= ends_at, errors::NOT_OVER);
            let key = (KIND_EXPEDITION, player_id, period);
            let mut board = self.boards.read(key);
            assert(board.game_id != 0, errors::NO_BOARD);
            assert(!board.claimed, errors::CLAIMED);
            let (tier, cobbles) = tier_of(board.total);
            assert(tier != 0, errors::NO_TIER);
            // [Effect] Claimed
            board.claimed = true;
            self.boards.write(key, board);
            // [Interaction] The Cobbles, at the level asked
            let mut contract = self.get_contract_mut();
            Purse::credit_at_level(ref contract, player_id, cobbles, CLAIM_LEVEL);
            self.emit(ExpeditionClaimed { player_id, period, tier, cobbles });
            cobbles
        }

        /// The board of `player_id` in `period`.
        fn board_of(
            self: @ComponentState<TContractState>, player_id: felt252, period: u32,
        ) -> Board {
            self.boards.read((KIND_EXPEDITION, player_id, period))
        }

        /// The salt of the draw `open` makes for `player_id` on `day` of `period`: the client's
        /// `request_random(Voyage, Source::Salt(salt))`.
        fn salt_of(
            self: @ComponentState<TContractState>, player_id: felt252, period: u32, day: u8,
        ) -> felt252 {
            let key = poseidon_hash_span(array![period.into(), player_id].span());
            draw_salt(DRAW_KIND, key, day.into())
        }

        /// The current period, open (`'Expedition: closed'`), and today in it: its day, the last
        /// (6) for a longer period. One read of the calendar.
        fn today(self: @ComponentState<TContractState>) -> (u32, u8) {
            let now = get_block_timestamp();
            let schedule = get_dep_component!(self, Calendar).at(KIND_EXPEDITION, now);
            assert(is_open(schedule, now), errors::CLOSED);
            let day = day_in_period(schedule, now);
            let last: u32 = (RATION.days - 1).into();
            let day = if day > last {
                last
            } else {
                day
            };
            (period_at(schedule, now), day.try_into().unwrap())
        }
    }

    /// A move on the kept game `game_id`, its tile checked (a free position with its neighbours
    /// in `u32`) and fitted.
    fn on_board(game_id: u32) -> EngineBoard {
        EngineBoard {
            game_id,
            player_id: 0,
            tile_limit: 0,
            starter: BoardTile { plan: 0, orientation: 0, x: 0, y: 0 },
            placed: array![].span(),
            checked: true,
            fits: true,
            kept: true,
        }
    }

    /// The side neighbours of `(x, y)`, on the map.
    fn sides(x: u32, y: u32) -> Array<(u32, u32)> {
        let mut out: Array<(u32, u32)> = array![];
        if on_map(x, y + 1) {
            out.append((x, y + 1));
        }
        if on_map(x + 1, y) {
            out.append((x + 1, y));
        }
        if on_map(x, y - 1) {
            out.append((x, y - 1));
        }
        if on_map(x - 1, y) {
            out.append((x - 1, y));
        }
        out
    }

    /// Whether `(x, y)` is next to the trail: a side neighbour that is the camp, a landmark's tile
    /// of a site reached, or a tile laid. The camp and the landmarks are known without a read; a
    /// laid tile costs one read of its position, made only when no known neighbour is on the
    /// trail.
    fn on_trail(game_id: u32, map: @ExpeditionMap, reached: u8, x: u32, y: u32) -> bool {
        let around = sides(x, y);
        let mut unknown: Array<(u32, u32)> = array![];
        for side in around {
            let (nx, ny) = side;
            if nx == CENTER && ny == CENTER {
                return true;
            }
            match written_at(*map.tiles, nx, ny) {
                Option::Some(index) => {
                    if reached & site_bit(site_of(index)) != 0 {
                        return true;
                    }
                },
                Option::None => unknown.append((nx, ny)),
            }
        }
        for side in unknown {
            let (nx, ny) = side;
            if StoreImpl::tile_id_at(game_id, nx, ny) != 0 {
                return true;
            }
        }
        false
    }

    /// The sites a tile laid at `(x, y)` reaches: those of the landmark tiles at its sides.
    fn reached_by(map: @ExpeditionMap, x: u32, y: u32) -> u8 {
        let mut reached: u8 = 0;
        for side in sides(x, y) {
            let (nx, ny) = side;
            if let Option::Some(index) = written_at(*map.tiles, nx, ny) {
                reached = reached | site_bit(site_of(index));
            }
        }
        reached
    }

    #[inline(always)]
    fn site_bit(site: u8) -> u8 {
        match site {
            0 => 1,
            1 => 2,
            2 => 4,
            3 => 8,
            _ => 16,
        }
    }

    /// The objectives a build at `(x, y)` completes (bit `i` for objective `i`), not done before:
    /// a site reached; the ring of a site's tile full (its bits in `board.surround`, set here); one
    /// closed structure of the category through every tile of the site, tested from the structure
    /// state only when the move scored (`gained`), a road or a city then closed by this tile, or,
    /// for a forest, on every build until done (a forest scores only if no road along it is open).
    fn assess(
        ref board: Board, map: @ExpeditionMap, x: u32, y: u32, gained: u32, built: u32,
    ) -> u8 {
        let mut fresh: u8 = 0;
        let mut index: u8 = 0;
        let mut bit: u8 = 1;
        while index != OBJECTIVES {
            let goal = objective(map, index);
            if board.done & bit == 0 {
                let done = if goal.kind == REACH {
                    board.reached & site_bit(goal.site) != 0
                } else if goal.kind == SURROUND {
                    let shift: u32 = surround_shift(index);
                    let centre = *map.tiles[goal.first.into()];
                    let set: u32 = ring_bit(centre, x, y).into() * shift;
                    let surround: u32 = board.surround.into() | set;
                    board.surround = surround.try_into().unwrap();
                    (surround / shift) & 0xff == 0xff
                } else if goal.kind == CLOSE && goal.category == FOREST {
                    // [Info] A forest may close and not score (an adjacent road open), and may
                    // score 0 points: tested on every build until done
                    closes_through(board.game_id, goal.category, built, goal.first, goal.count)
                } else {
                    gained > 0
                        && closes_through(
                            board.game_id, goal.category, built, goal.first, goal.count,
                        )
                };
                if done {
                    fresh = fresh | bit;
                }
            }
            index += 1;
            bit *= 2;
        }
        fresh
    }

    /// Whether one structure of `category` closed and scored by this move holds an area of the tile
    /// `built` and of every written tile `first` to `first + count - 1`: the closed roots of the
    /// built tile's areas, then each written tile's roots against them. A structure closes on the
    /// move that lays one of its tiles, so one closed through the site's tiles was closed by this
    /// move. A road or a city scores when it closes (a game of one player); a forest only if no
    /// road along it is open, which the engine's own scan of the forest tells
    /// (`structure::forest::scan`, as `assess_forest` runs it on this move), once, on the move
    /// that closes it through the site.
    fn closes_through(game_id: u32, category: u8, built: u32, first: u8, count: u8) -> bool {
        let mut structures = StructuresTrait::new(game_id);
        let (tile, refs) = StoreImpl::tile_with_refs(game_id, built);
        let (roots, areas) = roots_of(
            ref structures, tile.plan, tile.orientation, refs, category, true,
        );
        let mut at: u32 = 0;
        for root in roots {
            let area = *areas[at];
            at += 1;
            let mut all = true;
            let mut index = first;
            while index != first + count {
                let (written, written_refs) = StoreImpl::tile_with_refs(
                    game_id, PLACED_ID + index.into(),
                );
                let (theirs, _) = roots_of(
                    ref structures,
                    written.plan,
                    written.orientation,
                    written_refs,
                    category,
                    false,
                );
                if !contains(theirs.span(), root) {
                    all = false;
                    break;
                }
                index += 1;
            }
            if all {
                if category != FOREST {
                    return true;
                }
                let mut none: Option<Tally> = Option::None;
                let (open_road, _, _) = scan(tile, refs, area, ref structures, ref none);
                return !open_road;
            }
        }
        false
    }

    /// The roots of a tile's areas of `category` (`closed`: only the closed ones), and the area of
    /// the tile in each.
    fn roots_of(
        ref structures: Structures,
        plan: u8,
        orientation: u8,
        refs: u128,
        category: u8,
        closed: bool,
    ) -> (Array<u32>, Array<u8>) {
        let mut roots: Array<u32> = array![];
        let mut areas: Array<u8> = array![];
        let row = oriented::plan_row(plan, orientation);
        let mut count = oriented::start_count(row);
        let mut starts = oriented::starts(row);
        while count != 0 {
            let (_, area, rest) = oriented::next_start(starts);
            starts = rest;
            count -= 1;
            let area_row = oriented::area_row(plan, orientation, area);
            if tables::row_category(area_row) != category {
                continue;
            }
            let sid = ref_of(refs, area);
            if sid == 0 {
                continue;
            }
            let (root, record) = structures.find(sid);
            if (!closed || open_of(record) == 0) && !contains(roots.span(), root) {
                roots.append(root);
                areas.append(area);
            }
        }
        (roots, areas)
    }

    fn contains(items: Span<u32>, item: u32) -> bool {
        for value in items {
            if *value == item {
                return true;
            }
        }
        false
    }
}
