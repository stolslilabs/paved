//! Chest component (#1187, B3; `docs/architecture/village-rewards.md`): the chests of a player, in
//! `Account`. A game over grants one through the `Spoils` port (its rank and the caller's league);
//! the player opens one (one VRF draw: its plans and its chance of Cobbles) and claims one of its
//! plans into the inventory. The rules are `paved::chests::rules` (game-core's `rules/chests.ts`),
//! the slot `paved::chests::packing::Chests`, one felt per player.
//!
//! Ports: `Purse` (the Cobbles of an opening), `Stock` (the plan claimed) and `Draw` (the VRF), all
//! local in `Account`: opening and claiming call no other contract but the VRF's provider.

#[starknet::component]
pub mod ChestComponent {
    use paved::chests::errors;
    use paved::chests::packing::{Chests, ChestsPacking, ChestsTrait, entry, entry_fields};
    use paved::chests::rules::{
        CHEST_KIND, DAY, MAX_PENDING, ORIGIN_PVP, ORIGIN_STORY, RANK_EPIC, TOP_LEAGUE, draw,
        plan_at, pvp_granted,
    };
    use paved::level::curve::XP_STORY;
    use paved::ports::draw::DrawPort;
    use paved::ports::purse::PursePort;
    use paved::ports::spoils::Spoils;
    use paved::ports::stock::StockPort;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};
    use starknet::{get_block_timestamp, get_caller_address};

    /// Why a chest was not granted: the day's PvP cap reached, or the queue full.
    pub const DROPPED_DAILY_CAP: u8 = 1;
    pub const DROPPED_QUEUE_FULL: u8 = 2;

    #[storage]
    pub struct Storage {
        /// A player's chests (`paved::chests::packing::Chests`).
        pub chests: Map<felt252, Chests>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        ChestGranted: ChestGranted,
        ChestDropped: ChestDropped,
        ChestOpened: ChestOpened,
        ChestClaimed: ChestClaimed,
    }

    /// A chest added to the player's queue at `index`: `rank` 1 basic, 2 rare, 3 epic; `league` the
    /// caller's (its Cobble chance); `origin` 0 PvP, 1 Story.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct ChestGranted {
        #[key]
        pub player_id: felt252,
        pub rank: u8,
        pub league: u8,
        pub origin: u8,
        pub index: u8,
    }

    /// A chest not granted: `reason` 1 the day's 3 PvP chests already granted, 2 the queue full
    /// (`MAX_PENDING`).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct ChestDropped {
        #[key]
        pub player_id: felt252,
        pub rank: u8,
        pub origin: u8,
        pub reason: u8,
    }

    /// The oldest pending chest opened: its plans (a byte each, the first in the low byte, `rank`
    /// of them) and the Cobbles it held (0 or 10, credited to the purse).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct ChestOpened {
        #[key]
        pub player_id: felt252,
        pub rank: u8,
        pub origin: u8,
        pub plans: u32,
        pub cobbles: u8,
    }

    /// The open chest's plan `plan` taken into the inventory, `copies` the player holds after it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct ChestClaimed {
        #[key]
        pub player_id: felt252,
        pub plan: u8,
        pub copies: u16,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Purse: PursePort<TContractState>,
        impl Stock: StockPort<TContractState>,
        impl Draw: DrawPort<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// The chest of `spoils` (`paved::ports::spoils`), its caller checked by the host (the
        /// `Spoils` grant): none at rank 0 (no read); a PvP chest (source an attack) past the day's
        /// `PVP_CHESTS_PER_DAY`, or any chest past `MAX_PENDING` pending, is dropped with
        /// `ChestDropped`. A Story chest is outside the cap. The league is kept, stopped at
        /// `TOP_LEAGUE`. One read and one write of the slot.
        #[inline(always)]
        fn grant(ref self: ComponentState<TContractState>, player_id: felt252, spoils: Spoils) {
            if spoils.chest != 0 {
                self.queue(player_id, spoils);
            }
        }

        /// The grant of a chest (`grant`, rank not 0), apart: a game over with no chest pays its
        /// check only, not this body's.
        #[inline(never)]
        fn queue(ref self: ComponentState<TContractState>, player_id: felt252, spoils: Spoils) {
            let rank = spoils.chest;
            // [Check] A rank
            assert(rank <= RANK_EPIC, errors::INVALID_RANK);
            let origin = if spoils.source == XP_STORY {
                ORIGIN_STORY
            } else {
                ORIGIN_PVP
            };
            let league = if spoils.league > TOP_LEAGUE {
                TOP_LEAGUE
            } else {
                spoils.league
            };
            let mut chests = self.chests.read(player_id);
            // [Check] The day's PvP cap, then the queue's room: a chest beyond is dropped
            let day: u32 = (get_block_timestamp() / DAY).try_into().unwrap();
            let today = chests.today_at(day);
            if origin == ORIGIN_PVP && !pvp_granted(today) {
                self.emit(ChestDropped { player_id, rank, origin, reason: DROPPED_DAILY_CAP });
                return;
            }
            if chests.count >= MAX_PENDING {
                self.emit(ChestDropped { player_id, rank, origin, reason: DROPPED_QUEUE_FULL });
                return;
            }
            // [Effect] Queued, and counted in the day's cap if PvP
            let index = chests.count;
            chests.push(entry(rank, league, origin));
            if origin == ORIGIN_PVP {
                chests.day = day;
                chests.today = today + 1;
            }
            self.chests.write(player_id, chests);
            self.emit(ChestGranted { player_id, rank, league, origin, index });
        }

        /// The caller opens its oldest pending chest: one VRF draw, keyed by the player and its
        /// count of chests opened, gives its plans and its Cobbles; the Cobbles are credited at
        /// once, the plans wait for `claim_chest`. One chest is open at a time.
        ///
        /// The chest is never the caller's choice: the word of the next opening is fixed by its
        /// salt before it is revealed, and so is the chest it goes to (the oldest). A caller that
        /// reads the result and reverts gets the same word for the same chest again.
        #[inline(always)]
        fn open_chest(ref self: ComponentState<TContractState>) {
            let player_id: felt252 = get_caller_address().into();
            let mut chests = self.chests.read(player_id);
            // [Check] No chest open, a pending chest
            assert(chests.rank == 0, errors::CHEST_OPEN);
            assert(chests.count != 0, errors::NO_CHEST);
            // [Interaction] The draw (the provider's, the one call; `DrawableComponent` refuses a
            // second draw in the transaction, so a re-entry cannot open twice)
            let mut contract = self.get_contract_mut();
            let random = Draw::draw_random(ref contract, CHEST_KIND, player_id, chests.opened);
            // [Effect] The chest leaves the queue and is open
            let (rank, league, origin) = entry_fields(chests.take(0));
            let (plans, cobbles) = draw(rank, league, random);
            chests.opened += 1;
            chests.rank = rank;
            chests.plans = plans;
            chests.cobbles = cobbles.try_into().unwrap();
            self.chests.write(player_id, chests);
            if cobbles != 0 {
                Purse::credit(ref contract, player_id, cobbles);
            }
            self.emit(ChestOpened { player_id, rank, origin, plans, cobbles: chests.cobbles });
        }

        /// The caller takes the plan `choice` (0 first, under the open chest's rank) of its open
        /// chest into its inventory; the chest is then gone. No call.
        #[inline(always)]
        fn claim_chest(ref self: ComponentState<TContractState>, choice: u8) {
            let player_id: felt252 = get_caller_address().into();
            let mut chests = self.chests.read(player_id);
            // [Check] A chest open, a plan it shows
            assert(chests.rank != 0, errors::NOT_OPEN);
            assert(choice < chests.rank, errors::INVALID_CHOICE);
            let plan = plan_at(chests.plans, choice);
            // [Effect] The chest closed, the plan added
            chests.rank = 0;
            chests.plans = 0;
            chests.cobbles = 0;
            self.chests.write(player_id, chests);
            let mut contract = self.get_contract_mut();
            let copies = Stock::add(ref contract, player_id, plan, 1);
            self.emit(ChestClaimed { player_id, plan, copies });
        }

        /// A player's chests, `today` read at the block's day (0 after a day without a PvP grant).
        #[inline(always)]
        fn chests(self: @ComponentState<TContractState>, player_id: felt252) -> Chests {
            let mut chests = self.chests.read(player_id);
            let day: u32 = (get_block_timestamp() / DAY).try_into().unwrap();
            chests.today = chests.today_at(day);
            chests
        }
    }
}
