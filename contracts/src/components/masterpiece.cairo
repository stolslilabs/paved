//! Masterpiece component (#1198, C6; `docs/architecture/masterpiece.md`, "On chain"): the weekly
//! individual building event, one board per player for a week, twelve tiles a day, one in hand at
//! a time; only the best closed structure of the week's kind counts, ranked by a histogram. The
//! rules are game-core's `masterpiece.ts`; the pure ones are `paved::masterpiece`.
//!
//! - **A board** is an engine game keyed by `(player, period)` (`masterpieces`, one felt,
//!   `masterpiece::packing::Board`), the usual starter written at its first open (`Replay`, one
//!   library call); every tile is then played as one replayed move (one library call).
//! - **`open(period)`**: the first call of a day draws one VRF word (`Draw`): the cards of the
//!   days opened since the board's last open, if no board drew them yet (`RationComponent::
//!   day_bag_of`: the same twelve for every board), and the board's order from then on (its seed).
//!   A card waits in hand; the days missed wait, in day order.
//! - **`play`**: the card in hand laid (the engine's checks) or discarded (50 points off the
//!   masterpiece's); then the board's best: the closed structures of the week's kind that hold the
//!   laid tile, their size from their root record and their points by the engine's formula (a
//!   forest's from the engine's scan); a summer board's wonders and their crowns (`wonder_piece`).
//!   The histogram moves when the board's bucket does. No call, no draw.
//! - **`claim(period)`** after the period's end: the tier of the board's place, the count of the
//!   counted boards in the buckets above it plus 1, among the counted boards; paid through
//!   `PurseClaim`, no level asked (one call).
//!
//! The calendar is `SchedulableComponent`'s (kind `KIND_MASTERPIECE`), the days' cards
//! `RationComponent`'s, both in the same contract. Storage, flat: `masterpieces`, `histograms`,
//! `mp_wonders`, `mp_wonder_count`, `mp_forests`. Events: `MasterpieceOpened`,
//! `MasterpiecePlayed`, `MasterpieceClaimed`.

/// The kind of the Masterpiece's draws (`paved::vrf::draw_salt`), salted with the board's key and
/// the day.
pub const DRAW_KIND: felt252 = 'MASTERPIECE';

#[starknet::component]
pub mod MasterpieceComponent {
    use core::poseidon::poseidon_hash_span;
    use paved::components::ration::RationComponent;
    use paved::components::ration::RationComponent::InternalTrait as RationTrait;
    use paved::components::schedulable::SchedulableComponent;
    use paved::components::schedulable::SchedulableComponent::InternalTrait as CalendarTrait;
    use paved::constants::CENTER;
    use paved::engine::{Board as EngineBoard, BoardTile, ReplayMove};
    use paved::helpers::packing::MASK_32;
    use paved::masterpiece::histogram::{FELTS, above_and_total, counts, moved, slot_of};
    use paved::masterpiece::packing::{Board, BoardPacking, ENGINE_MAX, Wonder, WonderPacking};
    use paved::masterpiece::rules::{
        CITY, DAILY, DAYS, FOREST, ROAD, WONDER, WONDER_POINTS, WONDER_TILES, better, bucket_of,
        card_bit, counted, errors, forest_points, kind_of, next_card, score_of, tier_of,
    };
    use paved::ports::draw::DrawPort;
    use paved::ports::purse::PurseClaimPort;
    use paved::ports::replay::ReplayPort;
    use paved::ration::rules::plan_of;
    use paved::schedule::clock::{KIND_MASTERPIECE, day_in_period, is_open, period_at};
    use paved::store::StoreImpl;
    use paved::structure::assessment::structure_points;
    use paved::structure::forest::scan;
    use paved::structure::owners::Tally;
    use paved::structure::record::{open_of, ref_of, size_of};
    use paved::structure::state::{Structures, StructuresTrait};
    use paved::structure::{oriented, tables};
    use paved::vrf::draw_salt;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};
    use starknet::{get_block_timestamp, get_caller_address};
    use super::DRAW_KIND;

    /// The starter: `RFFFRFCFR` facing South at the centre.
    const STARTER_PLAN: u8 = 9;
    const SOUTH: u8 = 3;
    /// The tile limit of a board: the starter and the week's 84 cards.
    const TILE_LIMIT: u16 = 85;
    /// The engine's count of forests saturates there: a board at it reads every move's closings.
    const FORESTS_MAX: u8 = 63;

    #[storage]
    pub struct Storage {
        /// A player's board of a period (key `(player_id, period)`, `masterpiece::packing`).
        pub masterpieces: Map<(felt252, u32), Board>,
        /// The histogram of a period's counted boards: felt `i` of 8 (`masterpiece::histogram`).
        pub histograms: Map<(u32, u8), felt252>,
        /// A summer board's wonders laid (key `(game_id, index)`) and their count.
        pub mp_wonders: Map<(u32, u8), Wonder>,
        pub mp_wonder_count: Map<u32, u8>,
        /// The points plus 1 of a forest a summer board's engine scored (key `(game_id, root)`; 0:
        /// not scored), for the crowns of the wonders laid after it.
        pub mp_forests: Map<(u32, u32), u32>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        MasterpieceOpened: MasterpieceOpened,
        MasterpiecePlayed: MasterpiecePlayed,
        MasterpieceClaimed: MasterpieceClaimed,
    }

    /// A day opened on a board: its game, the day and the card in hand after it (`1 + 12 d + c`
    /// for card `c` of day `d`; 0: none).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct MasterpieceOpened {
        #[key]
        pub player_id: felt252,
        #[key]
        pub period: u32,
        pub game_id: u32,
        pub day: u8,
        pub hand: u8,
    }

    /// The card in hand laid (`orientation` 1 to 4 at `(x, y)`) or discarded (`orientation` 0):
    /// its plan, the masterpiece after it (`points`, `size`; size 0: none), the score, the bucket
    /// (plus 1; 0: not counted) and the next card in hand.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct MasterpiecePlayed {
        #[key]
        pub player_id: felt252,
        #[key]
        pub period: u32,
        pub plan: u8,
        pub orientation: u8,
        pub x: u32,
        pub y: u32,
        pub points: u32,
        pub size: u16,
        pub score: u32,
        pub bucket: u8,
        pub hand: u8,
    }

    /// A week's tier claimed: the board's place among the counted boards, its tier (5 the top 1 %
    /// to 1 a counted board) and its Cobbles.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct MasterpieceClaimed {
        #[key]
        pub player_id: felt252,
        #[key]
        pub period: u32,
        pub place: u32,
        pub counted: u32,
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
        /// The caller's open of today on its board of `period`, the current week: refused on a day
        /// opened (`'Masterpiece: day opened'`). The board is made at its first open, the cards of
        /// each day at its first open by any board. Returns the card in hand.
        fn open(ref self: ComponentState<TContractState>, period: u32) -> u8 {
            let player_id: felt252 = get_caller_address().into();
            let (current, day) = self.today();
            assert(current == period, errors::WRONG_PERIOD);
            // [Check] A day not opened yet
            let key = (player_id, period);
            let mut board = self.masterpieces.read(key);
            assert(day + 1 > board.last, errors::OPENED);
            // [Interaction] The day's word, salted with the board and the day
            let salt_key = poseidon_hash_span(array![period.into(), player_id].span());
            let mut contract = self.get_contract_mut();
            let word = Draw::draw_random(ref contract, DRAW_KIND, salt_key, day.into());
            // [Effect] The cards of the days opened now, at their first draw
            let mut rations = get_dep_component_mut!(ref self, Rations);
            let mut d = board.last;
            while d <= day {
                rations.day_bag_of(KIND_MASTERPIECE, period, d, word, DAILY);
                d += 1;
            }
            // [Effect] A new board: the starter written, by one replay of no move
            if board.game_id == 0 {
                let new = EngineBoard {
                    game_id: 0,
                    player_id,
                    tile_limit: TILE_LIMIT,
                    starter: BoardTile {
                        plan: STARTER_PLAN, orientation: SOUTH, x: CENTER, y: CENTER,
                    },
                    placed: array![].span(),
                    checked: false,
                    fits: false,
                    kept: true,
                };
                let mut contract = self.get_contract_mut();
                board.game_id = Replay::replay(ref contract, new, array![].span()).game_id;
            }
            // [Effect] The board's order from this word on, a card in hand
            board.last = day + 1;
            let low: u256 = word.into();
            board.seed = (low.low & MASK_32).try_into().unwrap();
            if board.hand == 0 {
                take(ref board);
            }
            self.masterpieces.write(key, board);
            self
                .emit(
                    MasterpieceOpened {
                        player_id, period, game_id: board.game_id, day, hand: board.hand,
                    },
                );
            board.hand
        }

        /// The card in the caller's hand, on its board of the current week, today opened: laid
        /// with `orientation` (1 to 4) at `(x, y)`, or discarded (`orientation` 0). Returns the
        /// board's score after it.
        fn play(ref self: ComponentState<TContractState>, orientation: u8, x: u32, y: u32) -> u32 {
            let player_id: felt252 = get_caller_address().into();
            let (period, day) = self.today();
            // [Check] A board, today opened, a card in hand
            let key = (player_id, period);
            let mut board = self.masterpieces.read(key);
            assert(board.game_id != 0, errors::NO_BOARD);
            assert(board.last == day + 1, errors::OPEN_FIRST);
            assert(board.hand != 0, errors::NO_TILE);
            let card = board.hand - 1;
            let cards = get_dep_component!(@self, Rations)
                .day_bags
                .read((KIND_MASTERPIECE, period, card / DAILY));
            let plan = plan_of(cards, card % DAILY);
            if orientation == 0 {
                // [Effect] A discard: 50 points off the masterpiece's; the engine's game never sees
                // it
                board.discards += 1;
            } else {
                // [Effect] Laid by the engine: free, matching its neighbours, then assessed
                let mut contract = self.get_contract_mut();
                let replayed = Replay::replay(
                    ref contract,
                    on_board(board.game_id),
                    array![ReplayMove { plan, discard: false, orientation, x, y }].span(),
                );
                // [Compute] Whether the move closed a structure the engine scored: its score up,
                // or (a forest scores even with 0 points) its count of forests
                let kind = kind_of(period);
                let mut scored = replayed.score > board.engine || board.engine == ENGINE_MAX;
                if kind == FOREST || kind == WONDER {
                    let forests = StoreImpl::forests_of(board.game_id);
                    scored = scored || forests != board.forests || forests == FORESTS_MAX;
                    board.forests = forests;
                }
                board
                    .engine = if replayed.score < ENGINE_MAX {
                        replayed.score
                    } else {
                        ENGINE_MAX
                    };
                // [Effect] The best structure of the week's kind, the move's closings read
                let (points, size) = if kind == WONDER {
                    self
                        .wonder_piece(
                            board.game_id,
                            replayed.last_tile,
                            plan,
                            x,
                            y,
                            scored,
                            board.points,
                            board.size,
                        )
                } else if scored {
                    best_closed(board.game_id, replayed.last_tile, kind)
                } else {
                    (0, 0)
                };
                if size != 0 && better(points, size, board.points, board.size) {
                    board.points = points;
                    board.size = size;
                }
            }
            // [Effect] The next card, then the histogram if the bucket moved
            board.moves += 1;
            board.hand = 0;
            take(ref board);
            let score = score_of(board.points, board.discards);
            let bucket = if counted(board.size) {
                1 + bucket_of(score)
            } else {
                0
            };
            if bucket != board.bucket {
                self.move_bucket(period, board.bucket, bucket);
                board.bucket = bucket;
            }
            self.masterpieces.write(key, board);
            self
                .emit(
                    MasterpiecePlayed {
                        player_id,
                        period,
                        plan,
                        orientation,
                        x,
                        y,
                        points: board.points,
                        size: board.size,
                        score,
                        bucket,
                        hand: board.hand,
                    },
                );
            score
        }

        /// The caller's tier of `period`, once the period is over (`'Masterpiece: week not
        /// over'`, a period before the current one, whatever the calendar's changes since): its
        /// place, 1 plus the counted boards of the buckets above its own, among the
        /// counted boards; paid once, one call. Returns the Cobbles.
        fn claim(ref self: ComponentState<TContractState>, period: u32) -> u32 {
            let player_id: felt252 = get_caller_address().into();
            // [Check] The period over: before the current one. The periods' indexes run on across
            // the calendar's changes (a new schedule starts at a boundary of the one before), so an
            // old week needs no schedule of its own, which the calendar may no longer hold
            let now = get_block_timestamp();
            let current = period_at(
                get_dep_component!(@self, Calendar).at(KIND_MASTERPIECE, now), now,
            );
            assert(period < current, errors::NOT_OVER);
            // [Check] A board counted, not claimed
            let key = (player_id, period);
            let mut board = self.masterpieces.read(key);
            assert(board.game_id != 0, errors::NO_BOARD);
            assert(!board.claimed, errors::CLAIMED);
            assert(board.bucket != 0, errors::NOT_COUNTED);
            // [Compute] The place, from the histogram
            let (above, total) = above_and_total(
                self.histogram_of(period).span(), board.bucket - 1,
            );
            let place = above + 1;
            let (tier, cobbles) = tier_of(place, total);
            // [Effect] Claimed
            board.claimed = true;
            self.masterpieces.write(key, board);
            // [Interaction] The Cobbles, no level asked
            let mut contract = self.get_contract_mut();
            Purse::credit_at_level(ref contract, player_id, cobbles, 0);
            self
                .emit(
                    MasterpieceClaimed { player_id, period, place, counted: total, tier, cobbles },
                );
            cobbles
        }

        /// The board of `player_id` in `period`.
        fn board_of(
            self: @ComponentState<TContractState>, player_id: felt252, period: u32,
        ) -> Board {
            self.masterpieces.read((player_id, period))
        }

        /// The 96 counters of `period`'s histogram, bucket 0 first.
        fn counts_of(self: @ComponentState<TContractState>, period: u32) -> Array<u32> {
            counts(self.histogram_of(period).span())
        }

        /// The 8 felts of `period`'s histogram.
        fn histogram_of(self: @ComponentState<TContractState>, period: u32) -> Array<felt252> {
            let mut felts: Array<felt252> = array![];
            let mut index: u8 = 0;
            while index != FELTS {
                felts.append(self.histograms.read((period, index)));
                index += 1;
            }
            felts
        }

        /// The salt of the draw `open` makes for `player_id` on `day` of `period`: the client's
        /// `request_random(Masterpiece, Source::Salt(salt))`.
        fn salt_of(
            self: @ComponentState<TContractState>, player_id: felt252, period: u32, day: u8,
        ) -> felt252 {
            let key = poseidon_hash_span(array![period.into(), player_id].span());
            draw_salt(DRAW_KIND, key, day.into())
        }

        /// The current period, open (`'Masterpiece: closed'`), and today in it: its day, the last
        /// (6) for a longer period. One read of the calendar.
        fn today(self: @ComponentState<TContractState>) -> (u32, u8) {
            let now = get_block_timestamp();
            let schedule = get_dep_component!(self, Calendar).at(KIND_MASTERPIECE, now);
            assert(is_open(schedule, now), errors::CLOSED);
            let day = day_in_period(schedule, now);
            let last: u32 = (DAYS - 1).into();
            let day = if day > last {
                last
            } else {
                day
            };
            (period_at(schedule, now), day.try_into().unwrap())
        }

        /// A board's bucket moved from `from` to `to` (each the bucket plus 1, 0: not counted):
        /// one counter less, one more, in one or two felts.
        fn move_bucket(ref self: ComponentState<TContractState>, period: u32, from: u8, to: u8) {
            if from != 0 && to != 0 {
                let (out_index, _, _) = slot_of(from - 1);
                let (in_index, _, _) = slot_of(to - 1);
                if out_index == in_index {
                    let packed = self.histograms.read((period, out_index));
                    let packed = moved(moved(packed, from - 1, false), to - 1, true);
                    self.histograms.write((period, out_index), packed);
                    return;
                }
            }
            if from != 0 {
                let (index, _, _) = slot_of(from - 1);
                let packed = self.histograms.read((period, index));
                self.histograms.write((period, index), moved(packed, from - 1, false));
            }
            if to != 0 {
                let (index, _, _) = slot_of(to - 1);
                let packed = self.histograms.read((period, index));
                self.histograms.write((period, index), moved(packed, to - 1, true));
            }
        }

        /// A summer move's best crowned wonder against the board's best (`best_points`,
        /// `best_size`): the better of the two. A wonder tile laid is kept. If the move closed a
        /// structure the engine scored (`scored`; a wonder scores 900 when its ring closes):
        ///
        /// - the move's closings of a road, a city or a forest that hold the laid tile, their
        ///   points as `best_closed` reads them; the forests registered for the crowns to come;
        /// - each wonder the move completes (laid, or next to the laid tile, its structure's
        ///   record closed: the engine's) crowned from its nine tiles (`crowned`);
        /// - each closing that would crown a wonder above the best (900 and its points, 9 and its
        ///   size) checked against the complete wonders within its reach (its size in side steps)
        ///   until one holds it on its nine tiles. A crown only grows, so a closing can only lift
        ///   the board's best to that: no other crown is read again.
        fn wonder_piece(
            ref self: ComponentState<TContractState>,
            game_id: u32,
            built: u32,
            plan: u8,
            x: u32,
            y: u32,
            scored: bool,
            best_points: u32,
            best_size: u16,
        ) -> (u32, u16) {
            let mut best_points = best_points;
            let mut best_size = best_size;
            let wonders = self.mp_wonder_count.read(game_id);
            let area = oriented::wonder_area(plan);
            if !scored {
                // [Effect] A wonder laid with its ring open: kept, crowned when it closes
                if area != 0 {
                    self.mp_wonders.write((game_id, wonders), Wonder { x, y, complete: false });
                    self.mp_wonder_count.write(game_id, wonders + 1);
                }
                return (best_points, best_size);
            }
            let mut structures = StructuresTrait::new(game_id);
            let (tile, refs) = StoreImpl::tile_with_refs(game_id, built);
            // [Effect] The move's closings of a road, a city or a forest; the scored forests kept
            let mut roots: Array<u32> = array![];
            let mut categories: Array<u8> = array![];
            let mut points: Array<u32> = array![];
            let mut sizes: Array<u16> = array![];
            let row = oriented::plan_row(tile.plan, tile.orientation);
            let mut count = oriented::start_count(row);
            let mut starts = oriented::starts(row);
            while count != 0 {
                let (_, at, rest) = oriented::next_start(starts);
                starts = rest;
                count -= 1;
                let category = tables::row_category(
                    oriented::area_row(tile.plan, tile.orientation, at),
                );
                if category != ROAD && category != CITY && category != FOREST {
                    continue;
                }
                let sid = ref_of(refs, at);
                if sid == 0 {
                    continue;
                }
                let (root, record) = structures.find(sid);
                if open_of(record) != 0 || contains(roots.span(), root) {
                    continue;
                }
                let size = size_of(record);
                let value = if category == FOREST {
                    let mut none: Option<Tally> = Option::None;
                    let (open_road, roads, cities) = scan(tile, refs, at, ref structures, ref none);
                    if open_road {
                        continue;
                    }
                    let value = forest_points(size, roads + cities);
                    self.mp_forests.write((game_id, root), value + 1);
                    value
                } else {
                    structure_points(category.into(), size.into(), record)
                };
                roots.append(root);
                categories.append(category);
                points.append(value);
                sizes.append(size);
            }
            // [Compute] The wonders this move completes, crowned; the complete ones kept
            let mut xs: Array<u32> = array![];
            let mut ys: Array<u32> = array![];
            let mut index: u8 = 0;
            while index != wonders {
                let mut wonder = self.mp_wonders.read((game_id, index));
                if !wonder.complete
                    && next_to(wonder.x, wonder.y, x, y)
                    && wonder_closed(game_id, wonder, ref structures) {
                    wonder.complete = true;
                    self.mp_wonders.write((game_id, index), wonder);
                    let (p, s) = self.crowned(game_id, wonder.x, wonder.y, ref structures);
                    if better(p, s, best_points, best_size) {
                        best_points = p;
                        best_size = s;
                    }
                }
                if wonder.complete {
                    xs.append(wonder.x);
                    ys.append(wonder.y);
                }
                index += 1;
            }
            // [Effect] The laid tile, if it is a wonder: kept, and crowned if complete
            if area != 0 {
                let (_, record) = structures.find(ref_of(refs, area));
                let complete = open_of(record) == 0;
                self.mp_wonders.write((game_id, wonders), Wonder { x, y, complete });
                self.mp_wonder_count.write(game_id, wonders + 1);
                if complete {
                    let (p, s) = self.crowned(game_id, x, y, ref structures);
                    if better(p, s, best_points, best_size) {
                        best_points = p;
                        best_size = s;
                    }
                }
            }
            // [Compute] Each closing that would lift the best, on a complete wonder's tiles
            let mut closing: u32 = 0;
            while closing != roots.len() {
                let p = WONDER_POINTS + *points[closing];
                let s = WONDER_TILES + *sizes[closing];
                if better(p, s, best_points, best_size) {
                    let mut at: u32 = 0;
                    while at != xs.len() {
                        let (wx, wy) = (*xs[at], *ys[at]);
                        if within(wx, wy, x, y, *sizes[closing])
                            && holds(
                                game_id,
                                wx,
                                wy,
                                *roots[closing],
                                *categories[closing],
                                ref structures,
                            ) {
                            best_points = p;
                            best_size = s;
                            break;
                        }
                        at += 1;
                    }
                }
                closing += 1;
            }
            (best_points, best_size)
        }

        /// A complete wonder at `(wx, wy)` crowned: its 900 points and 9 tiles, plus the points and
        /// size of the best closed road, city or forest (a forest only if the engine scored it:
        /// `mp_forests`) with an area on one of its nine tiles.
        fn crowned(
            self: @ComponentState<TContractState>,
            game_id: u32,
            wx: u32,
            wy: u32,
            ref structures: Structures,
        ) -> (u32, u16) {
            let mut best_points: u32 = 0;
            let mut best_size: u16 = 0;
            let mut seen: Array<u32> = array![];
            let mut cx = wx - 1;
            while cx != wx + 2 {
                let mut cy = wy - 1;
                while cy != wy + 2 {
                    let (tile, refs) = StoreImpl::tile_at(game_id, cx, cy);
                    let row = oriented::plan_row(tile.plan, tile.orientation);
                    let mut count = oriented::start_count(row);
                    let mut starts = oriented::starts(row);
                    while count != 0 {
                        let (_, area, rest) = oriented::next_start(starts);
                        starts = rest;
                        count -= 1;
                        let category = tables::row_category(
                            oriented::area_row(tile.plan, tile.orientation, area),
                        );
                        if category != ROAD && category != CITY && category != FOREST {
                            continue;
                        }
                        let sid = ref_of(refs, area);
                        if sid == 0 {
                            continue;
                        }
                        let (root, record) = structures.find(sid);
                        if open_of(record) != 0 || contains(seen.span(), root) {
                            continue;
                        }
                        seen.append(root);
                        let size = size_of(record);
                        let points = if category == FOREST {
                            let kept = self.mp_forests.read((game_id, root));
                            if kept == 0 {
                                continue;
                            }
                            kept - 1
                        } else {
                            structure_points(category.into(), size.into(), record)
                        };
                        if better(points, size, best_points, best_size) {
                            best_points = points;
                            best_size = size;
                        }
                    }
                    cy += 1;
                }
                cx += 1;
            }
            (WONDER_POINTS + best_points, WONDER_TILES + best_size)
        }
    }

    /// Takes a board's next card into its hand (none when the days opened have none left).
    fn take(ref board: Board) {
        let card = next_card(board.gone, board.last, board.seed);
        if card != 0 {
            board.hand = card;
            board.gone = board.gone | card_bit(card);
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

    /// The best closed structure of `category` (a road, a city or a forest) that holds the tile
    /// `built`, as the engine scored it on this move (`(points, size)`, size 0: none). A structure
    /// that holds the tile laid and is closed was closed by this move. Its size is its root
    /// record's; a road's or a city's points are the engine's formula on it
    /// (`assessment::structure_points`); a forest scores only if no road along it is open, its
    /// points from the roads and cities along it: the engine's own scan of it
    /// (`structure::forest::scan`, what `assess_forest` ran on this move).
    fn best_closed(game_id: u32, built: u32, category: u8) -> (u32, u16) {
        let mut structures = StructuresTrait::new(game_id);
        let (tile, refs) = StoreImpl::tile_with_refs(game_id, built);
        let mut best_points: u32 = 0;
        let mut best_size: u16 = 0;
        let mut seen: Array<u32> = array![];
        let row = oriented::plan_row(tile.plan, tile.orientation);
        let mut count = oriented::start_count(row);
        let mut starts = oriented::starts(row);
        while count != 0 {
            let (_, area, rest) = oriented::next_start(starts);
            starts = rest;
            count -= 1;
            let area_row = oriented::area_row(tile.plan, tile.orientation, area);
            if tables::row_category(area_row) != category {
                continue;
            }
            let sid = ref_of(refs, area);
            if sid == 0 {
                continue;
            }
            let (root, record) = structures.find(sid);
            if open_of(record) != 0 || contains(seen.span(), root) {
                continue;
            }
            seen.append(root);
            let size = size_of(record);
            let points = if category == FOREST {
                let mut none: Option<Tally> = Option::None;
                let (open_road, roads, cities) = scan(tile, refs, area, ref structures, ref none);
                if open_road {
                    continue;
                }
                forest_points(size, roads + cities)
            } else {
                structure_points(category.into(), size.into(), record)
            };
            if better(points, size, best_points, best_size) {
                best_points = points;
                best_size = size;
            }
        }
        (best_points, best_size)
    }

    /// Whether the wonder at `wonder` is complete: its structure's record closed (the 8 cells
    /// around it taken; the engine scored it on the move that closed it).
    fn wonder_closed(game_id: u32, wonder: Wonder, ref structures: Structures) -> bool {
        let (tile, refs) = StoreImpl::tile_at(game_id, wonder.x, wonder.y);
        let (_, record) = structures.find(ref_of(refs, oriented::wonder_area(tile.plan)));
        open_of(record) == 0
    }

    /// Whether one of the nine tiles of the wonder at `(wx, wy)` holds an area of `category` whose
    /// structure's root is `root`.
    fn holds(
        game_id: u32, wx: u32, wy: u32, root: u32, category: u8, ref structures: Structures,
    ) -> bool {
        let mut cx = wx - 1;
        while cx != wx + 2 {
            let mut cy = wy - 1;
            while cy != wy + 2 {
                let (tile, refs) = StoreImpl::tile_at(game_id, cx, cy);
                let row = oriented::plan_row(tile.plan, tile.orientation);
                let mut count = oriented::start_count(row);
                let mut starts = oriented::starts(row);
                while count != 0 {
                    let (_, area, rest) = oriented::next_start(starts);
                    starts = rest;
                    count -= 1;
                    let area_row = oriented::area_row(tile.plan, tile.orientation, area);
                    if tables::row_category(area_row) != category {
                        continue;
                    }
                    let sid = ref_of(refs, area);
                    if sid != 0 {
                        let (found, _) = structures.find(sid);
                        if found == root {
                            return true;
                        }
                    }
                }
                cy += 1;
            }
            cx += 1;
        }
        false
    }

    /// Whether `(x, y)` is one of the 8 cells around `(wx, wy)`.
    fn next_to(wx: u32, wy: u32, x: u32, y: u32) -> bool {
        x + 1 >= wx && x <= wx + 1 && y + 1 >= wy && y <= wy + 1 && (x != wx || y != wy)
    }

    /// Whether a structure of `reach` nodes holding `(x, y)` may hold one of the nine tiles of the
    /// wonder at `(wx, wy)`: its tiles, at most its nodes, lie at most `reach - 1` side steps from
    /// `(x, y)`.
    fn within(wx: u32, wy: u32, x: u32, y: u32, reach: u16) -> bool {
        let dx = if x > wx {
            x - wx
        } else {
            wx - x
        };
        let dy = if y > wy {
            y - wy
        } else {
            wy - y
        };
        let dx = if dx > 0 {
            dx - 1
        } else {
            0
        };
        let dy = if dy > 0 {
            dy - 1
        } else {
            0
        };
        dx + dy < reach.into()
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
