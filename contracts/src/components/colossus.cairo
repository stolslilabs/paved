//! Colossus component (#1199, C7; `docs/architecture/colossus.md`, "On chain"): the weekly
//! collective event, one site for the whole server for a week, every builder laying three tiles a
//! day on the same boards. The rules are game-core's `colossus.ts`; the pure ones are
//! `paved::colossus`.
//!
//! - **`open(period)`**, anyone, once a week: one VRF word (`Draw`), the week's seed; the site's
//!   size from the builders of the last Colossus opened (`rules::rings_for`).
//! - **`raise(period, board)`**, anyone, once a board: its start drawn from the week's seed
//!   (`colossus::draw`), the structures it closes set as stones of nobody. Every board of the
//!   site is raised before the week's first tile, so the gauge counts every start as the
//!   client's does.
//! - **`place(board, card, orientation, x, y)`**: a card of the caller's hand (Poseidon of the
//!   week's seed, the day and the address: no draw) laid in a hole under the placing rules and the
//!   two fair-play rules (`colossus::grid`); the structures it closes set their stones, the
//!   caller's (`colossus::stones`); then every hole no card can take any more is sealed, and what
//!   the seals close is the caller's too. The gauge, the tiers, the top ten. No call.
//! - **`claim(periods)`**: the tiers reached (from the moment they are) and, of ended weeks, the
//!   top ten's Cobbles, for several weeks at once, paid through `PurseClaim` (one call).
//!
//! The calendar is `SchedulableComponent`'s (kind `KIND_COLOSSUS`) in the same contract. Storage,
//! flat: `col_sites`, `col_seeds`, `col_last`, `col_boards`, `col_cells`, `col_builders`,
//! `col_top_players`, `col_top_scores`. Events: `ColossusOpened`, `BoardRaised`, `TilePlaced`,
//! `TierReached`, `ColossusCompleted`, `ColossusClaimed`.

/// The kind of the Colossus's draw (`paved::vrf::draw_salt`), salted with the period.
pub const DRAW_KIND: felt252 = 'COLOSSUS';

#[starknet::component]
pub mod ColossusComponent {
    use paved::colossus::draw::draw_board;
    use paved::colossus::grid::{Grid, GridTrait, code_of};
    use paved::colossus::packing::{Board, Builder, Place, Site, before, score_of, score_word};
    use paved::colossus::rules::{
        DAYS, DISTRICT, HEART, HEART_SHARE, HOLES_PER_64, TIERS, TOP, card_bit, cells, districts,
        errors, hand_plan, in_hand, kind_of, rings_for, stones_for, tier, top_cobbles,
    };
    use paved::colossus::stones::{
        Visited, seal, settle_all, settle_full, settle_laid, settle_sealed,
    };
    use paved::components::schedulable::SchedulableComponent;
    use paved::components::schedulable::SchedulableComponent::InternalTrait as CalendarTrait;
    use paved::ports::draw::DrawPort;
    use paved::ports::purse::PurseClaimPort;
    use paved::schedule::clock::{KIND_COLOSSUS, day_in_period, is_open, period_at};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{get_block_timestamp, get_caller_address};
    use super::DRAW_KIND;

    #[storage]
    pub struct Storage {
        /// A week's site (`colossus::packing::Site`) and its seed (the VRF word of its open).
        pub col_sites: Map<u32, Site>,
        pub col_seeds: Map<u32, felt252>,
        /// The last period opened, plus 1 (0: none): the next open sizes its site from its
        /// builders.
        pub col_last: u32,
        /// A board's counters (key `(period, board)`, 0 the heart) and its cells, 31 a felt (key
        /// `(period, board, felt)`).
        pub col_boards: Map<(u32, u32), Board>,
        pub col_cells: Map<(u32, u32, u8), felt252>,
        /// A builder's week (key `(player_id, period)`).
        pub col_builders: Map<(felt252, u32), Builder>,
        /// The top ten of a week, by place 0 to 9: the builder and their score felt
        /// (`packing::score_word`).
        pub col_top_players: Map<(u32, u8), felt252>,
        pub col_top_scores: Map<(u32, u8), felt252>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        ColossusOpened: ColossusOpened,
        BoardRaised: BoardRaised,
        TilePlaced: TilePlaced,
        TierReached: TierReached,
        ColossusCompleted: ColossusCompleted,
        ColossusClaimed: ColossusClaimed,
    }

    /// A week's site opened: its rings and its seed.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct ColossusOpened {
        #[key]
        pub period: u32,
        pub rings: u8,
        pub seed: felt252,
    }

    /// A board's start drawn: the stones of nobody it sets.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct BoardRaised {
        #[key]
        pub period: u32,
        pub board: u32,
        pub stones: u32,
    }

    /// A tile laid: its card and plan, where, the stones it set (the builder's), the holes sealed
    /// after it (cells, `y x size + x`), and the site's stones after it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct TilePlaced {
        #[key]
        pub player_id: felt252,
        #[key]
        pub period: u32,
        pub board: u32,
        pub card: u8,
        pub plan: u8,
        pub orientation: u8,
        pub x: u32,
        pub y: u32,
        pub stones: u32,
        pub sealed: Span<u32>,
        pub gauge: u32,
    }

    /// A tier of the gauge reached (1 at 50 %: the heart opens), and when.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct TierReached {
        #[key]
        pub period: u32,
        pub tier: u8,
        pub at: u64,
    }

    /// The site complete: the builder whose tile completed it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct ColossusCompleted {
        #[key]
        pub period: u32,
        pub capstone: felt252,
    }

    /// A week's Cobbles claimed: the tiers claimed now (bit `t`), the top ten's place (0: none
    /// claimed now) and the Cobbles.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct ColossusClaimed {
        #[key]
        pub player_id: felt252,
        #[key]
        pub period: u32,
        pub tiers: u8,
        pub place: u8,
        pub cobbles: u32,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Draw: DrawPort<TContractState>,
        impl Purse: PurseClaimPort<TContractState>,
        impl Calendar: SchedulableComponent::HasComponent<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// Opens the current week's site: its seed (one VRF word) and its size, from the builders
        /// of the last site opened. Anyone, once (`'Colossus: opened'`).
        fn open(ref self: ComponentState<TContractState>, period: u32) -> u8 {
            let (current, _) = self.today();
            assert(current == period, errors::WRONG_PERIOD);
            let mut site = self.col_sites.read(period);
            assert(!site.opened, errors::OPENED);
            // [Interaction] The week's word
            let mut contract = self.get_contract_mut();
            let seed = Draw::draw_random(ref contract, DRAW_KIND, period.into(), 0);
            // [Effect] The size, from the last Colossus's builders
            let last = self.col_last.read();
            let builders = if last == 0 {
                0
            } else {
                self.col_sites.read(last - 1).builders
            };
            site.opened = true;
            site.rings = rings_for(builders);
            self.col_sites.write(period, site);
            self.col_seeds.write(period, seed);
            self.col_last.write(period + 1);
            self.emit(ColossusOpened { period, rings: site.rings, seed });
            site.rings
        }

        /// Draws the start of board `board` (0 the heart) of the current week's site: anyone, once
        /// (`'Colossus: raised'`). The structures its tiles close are stones of nobody. Returns
        /// them.
        fn raise(ref self: ComponentState<TContractState>, period: u32, board: u32) -> u32 {
            let (current, _) = self.today();
            assert(current == period, errors::WRONG_PERIOD);
            let mut site = self.col_sites.read(period);
            assert(site.opened, errors::NOT_OPENED);
            assert(board <= districts(site.rings), errors::NO_BOARD);
            let mut state = self.col_boards.read((period, board));
            assert(!state.raised, errors::RAISED);
            // [Effect] The start, its closed structures' stones
            let size = size_of(board);
            let holes = size * size * HOLES_PER_64 / 64;
            let mut grid = draw_board(
                self.col_seeds.read(period), board, size, holes, kind_of(period),
            );
            let mut visited: Visited = Default::default();
            let stones = settle_all(ref grid, ref visited);
            self.write_cells(period, board, ref grid, array![].span());
            state.raised = true;
            state.holes = holes.try_into().unwrap();
            state.stones = stones.try_into().unwrap();
            self.col_boards.write((period, board), state);
            site.stones += stones;
            site.raised += 1;
            self.reach(period, ref site, get_block_timestamp());
            self.col_sites.write(period, site);
            self.emit(BoardRaised { period, board, stones });
            stones
        }

        /// Lays card `card` of the caller's hand (`3 d + s`, a card of today or yesterday) with
        /// `orientation` at `(x, y)` (0, 0 the south-west cell) of board `board` of the current
        /// week. Returns the stones it set, the caller's.
        fn place(
            ref self: ComponentState<TContractState>,
            board: u32,
            card: u8,
            orientation: u8,
            x: u32,
            y: u32,
        ) -> u32 {
            let player_id: felt252 = get_caller_address().into();
            let now = get_block_timestamp();
            let (period, day) = self.today();
            // [Check] The site: opened, not complete
            let mut site = self.col_sites.read(period);
            assert(site.opened, errors::NOT_OPENED);
            let site_cells = cells(site.rings);
            assert(site.stones < site_cells, errors::COMPLETE);
            // [Check] The card in hand
            let key = (player_id, period);
            let mut builder = self.col_builders.read(key);
            assert(in_hand(card, day, builder.used), errors::NOT_IN_HAND);
            // [Check] The board: one of the site's, the heart open; every board raised (the
            // client's gauge counts every board's start from the week's start)
            assert(board <= districts(site.rings), errors::NO_BOARD);
            if board == 0 {
                assert(site.stones >= stones_for(site_cells, HEART_SHARE), errors::HEART_CLOSED);
            }
            assert(site.raised.into() == districts(site.rings) + 1, errors::NOT_RAISED);
            let mut state = self.col_boards.read((period, board));
            // [Check] The placement: a hole, its edges, the two fair-play rules
            let size = size_of(board);
            assert(x < size && y < size, errors::NOT_A_HOLE);
            assert(orientation >= 1 && orientation <= 4, errors::CANNOT_PLACE);
            let plan = hand_plan(self.col_seeds.read(period), player_id, card);
            let loaded = self.read_cells(period, board);
            let mut grid = GridTrait::load(size, loaded.span());
            let cell = y * size + x;
            let refused = grid.refusal(plan, orientation, cell);
            if refused != 0 {
                core::panic_with_felt252(refused);
            }
            // [Effect] The tile laid, the structures it closes
            grid.set(cell, code_of(plan, orientation));
            let mut holes: u32 = state.holes.into() - 1;
            let mut visited: Visited = Default::default();
            let mut stones = if holes == 0 {
                settle_full(ref grid)
            } else {
                settle_laid(ref grid, ref visited, cell)
            };
            // [Effect] The holes no card can take any more are sealed: near the tile, then near
            // the holes sealed, until none (`GridTrait::dead_near`)
            let mut sealed: Array<u32> = array![];
            let mut changed: Span<u32> = array![cell].span();
            while holes != 0 {
                let dead = grid.dead_near(changed);
                if dead.len() == 0 {
                    break;
                }
                for at in dead.span() {
                    seal(ref grid, *at);
                    sealed.append(*at);
                }
                holes -= dead.len();
                let mut visited: Visited = Default::default();
                for at in dead.span() {
                    stones += settle_sealed(ref grid, ref visited, *at);
                }
                if holes == 0 {
                    stones += settle_full(ref grid);
                }
                changed = dead.span();
            }
            self.write_cells(period, board, ref grid, loaded.span());
            let added = stones + sealed.len();
            state.holes = holes.try_into().unwrap();
            state.stones += added.try_into().unwrap();
            self.col_boards.write((period, board), state);
            // [Effect] The builder: the card used, the tile, the stones and the top ten
            builder.used = builder.used | card_bit(card);
            builder.tiles += 1;
            let first = builder.tiles == 1;
            if first {
                site.builders += 1;
            }
            // A builder is ranked from their first tile, with no stone too (the client's ranking
            // holds every builder who laid a tile); their time moves only with their stones
            if stones != 0 || first {
                builder.stones += stones;
                builder.at = now;
                self.rank(period, player_id, ref builder);
            }
            self.col_builders.write(key, builder);
            // [Effect] The gauge: the tiers, the completion
            site.stones += added;
            self.reach(period, ref site, now);
            if site.stones >= site_cells {
                self.emit(ColossusCompleted { period, capstone: player_id });
            }
            self.col_sites.write(period, site);
            self
                .emit(
                    TilePlaced {
                        player_id,
                        period,
                        board,
                        card,
                        plan,
                        orientation,
                        x,
                        y,
                        stones,
                        sealed: sealed.span(),
                        gauge: site.stones,
                    },
                );
            stones
        }

        /// The caller's Cobbles of `periods`: each tier reached and not claimed, if the caller laid
        /// a tile that week; and, once the week is over, its top ten's (150, 100, 75, then 50).
        /// One call. Returns the Cobbles.
        fn claim(ref self: ComponentState<TContractState>, periods: Span<u32>) -> u32 {
            let player_id: felt252 = get_caller_address().into();
            let now = get_block_timestamp();
            let current = period_at(
                get_dep_component!(@self, Calendar).at(KIND_COLOSSUS, now), now,
            );
            let mut total: u32 = 0;
            for period in periods {
                let period = *period;
                let key = (player_id, period);
                let mut builder = self.col_builders.read(key);
                if builder.tiles == 0 {
                    continue;
                }
                let site = self.col_sites.read(period);
                let mut cobbles: u32 = 0;
                let mut tiers: u8 = 0;
                let mut t: u8 = 0;
                let mut bit: u8 = 1;
                while t < TIERS {
                    if site.tiers & bit != 0 && builder.claimed & bit == 0 {
                        let (_, pays) = tier(t);
                        cobbles += pays;
                        tiers = tiers | bit;
                    }
                    t += 1;
                    bit *= 2;
                }
                builder.claimed = builder.claimed | tiers;
                let mut place: u8 = 0;
                if period < current && builder.in_top && !builder.top_claimed {
                    place = self.place_of(period, player_id);
                    cobbles += top_cobbles(place);
                    builder.top_claimed = true;
                }
                if cobbles == 0 {
                    continue;
                }
                self.col_builders.write(key, builder);
                self.emit(ColossusClaimed { player_id, period, tiers, place, cobbles });
                total += cobbles;
            }
            assert(total != 0, errors::NOTHING);
            let mut contract = self.get_contract_mut();
            Purse::credit_at_level(ref contract, player_id, total, 0);
            total
        }

        /// The current period and its day (0 Monday, 6 at most), the site open.
        fn today(self: @ComponentState<TContractState>) -> (u32, u8) {
            let now = get_block_timestamp();
            let schedule = get_dep_component!(self, Calendar).at(KIND_COLOSSUS, now);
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

        /// The tiers the site's stones reach now, each once, at `at`.
        fn reach(ref self: ComponentState<TContractState>, period: u32, ref site: Site, at: u64) {
            let site_cells = cells(site.rings);
            let mut t: u8 = 0;
            let mut bit: u8 = 1;
            while t < TIERS {
                let (share, _) = tier(t);
                if site.tiers & bit == 0 && site.stones >= stones_for(site_cells, share) {
                    site.tiers = site.tiers | bit;
                    self.emit(TierReached { period, tier: t, at });
                }
                t += 1;
                bit *= 2;
            }
        }

        /// The builder's place in the top ten after their first tile or after their stones grew:
        /// compared with the last place if they are not in it (one read), else moved up from their
        /// place.
        fn rank(
            ref self: ComponentState<TContractState>,
            period: u32,
            player_id: felt252,
            ref builder: Builder,
        ) {
            let me = Place { player: player_id, stones: builder.stones, at: builder.at };
            let mut index: u8 = 0;
            if builder.in_top {
                while index < TOP {
                    if self.col_top_players.read((period, index)) == player_id {
                        break;
                    }
                    index += 1;
                }
            } else {
                let last = self.place_at(period, TOP - 1);
                if !before(me, last) {
                    return;
                }
                if last.player != 0 {
                    // [Effect] The last place's builder leaves the top ten
                    let mut out = self.col_builders.read((last.player, period));
                    out.in_top = false;
                    self.col_builders.write((last.player, period), out);
                }
                builder.in_top = true;
                index = TOP - 1;
            }
            while index > 0 {
                let above = self.place_at(period, index - 1);
                if !before(me, above) {
                    break;
                }
                self.col_top_players.write((period, index), above.player);
                self.col_top_scores.write((period, index), score_word(above.stones, above.at));
                index -= 1;
            }
            self.col_top_players.write((period, index), player_id);
            self.col_top_scores.write((period, index), score_word(me.stones, me.at));
        }

        fn place_at(self: @ComponentState<TContractState>, period: u32, index: u8) -> Place {
            let player = self.col_top_players.read((period, index));
            let (stones, at) = score_of(self.col_top_scores.read((period, index)));
            Place { player, stones, at }
        }

        /// The place (1 first) of a builder of the top ten.
        fn place_of(self: @ComponentState<TContractState>, period: u32, player_id: felt252) -> u8 {
            let mut index: u8 = 0;
            while index < TOP {
                if self.col_top_players.read((period, index)) == player_id {
                    return index + 1;
                }
                index += 1;
            }
            0
        }

        /// The top ten of a week, the first first (empty places left out).
        fn top_of(self: @ComponentState<TContractState>, period: u32) -> Array<Place> {
            let mut places = array![];
            let mut index: u8 = 0;
            while index < TOP {
                let place = self.place_at(period, index);
                if place.player == 0 {
                    break;
                }
                places.append(place);
                index += 1;
            }
            places
        }

        /// A board's felts.
        fn read_cells(
            self: @ComponentState<TContractState>, period: u32, board: u32,
        ) -> Array<felt252> {
            let size = size_of(board);
            let count: u8 = ((size * size + 30) / 31).try_into().unwrap();
            let mut felts = array![];
            let mut i: u8 = 0;
            while i < count {
                felts.append(self.col_cells.read((period, board, i)));
                i += 1;
            }
            felts
        }

        /// A board's cells, one per byte (rows from the south).
        fn cells_of(self: @ComponentState<TContractState>, period: u32, board: u32) -> Array<u8> {
            let size = size_of(board);
            let felts = self.read_cells(period, board);
            let mut grid = GridTrait::load(size, felts.span());
            let mut out = array![];
            let mut cell: u32 = 0;
            while cell < size * size {
                out.append(grid.get(cell));
                cell += 1;
            }
            out
        }

        /// Writes the felts of a board that differ from `loaded` (all of them when it is empty).
        fn write_cells(
            ref self: ComponentState<TContractState>,
            period: u32,
            board: u32,
            ref grid: Grid,
            loaded: Span<felt252>,
        ) {
            let felts = grid.felts();
            let mut i: u32 = 0;
            for felt in felts {
                if loaded.len() == 0 || *loaded.at(i) != felt {
                    self.col_cells.write((period, board, i.try_into().unwrap()), felt);
                }
                i += 1;
            }
        }
    }

    /// A board's side: the heart's 16, a district's 8.
    #[inline(always)]
    pub fn size_of(board: u32) -> u32 {
        if board == 0 {
            HEART.into()
        } else {
            DISTRICT.into()
        }
    }
}
