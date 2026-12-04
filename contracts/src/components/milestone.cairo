//! Milestone component (#1191, B7; `docs/architecture/quests.md`, "As built: milestones and the
//! tutorial on chain"): the milestones of a player's day and week (game-core's `rules/quests.ts`).
//! The reports that complete a quest count it here (`add_done`, the `Milestones` port's local
//! side); a claim reads that one slot, pays through the `Purse` port and tells the tutorial a day's
//! milestone was claimed (`Tutorial` port). The rules are `paved::missions::milestones`.
//!
//! Storage, flat: `periods` (key `(player_id, kind)`, `MilestonePeriod`: one reusable slot a kind,
//! holding its period). Event:
//! `MilestoneClaimed`.

#[starknet::component]
pub mod MilestoneComponent {
    use paved::missions::milestones::{
        MilestonePeriod, MilestonePeriodPacking, add_done, in_period, milestone, milestone_bit,
        milestone_refusal,
    };
    use paved::missions::rules::DAILY;
    use paved::missions::tutorial::STEP_MILESTONE;
    use paved::ports::purse::PursePort;
    use paved::ports::tutorial::TutorialPort;
    use starknet::get_caller_address;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};

    #[storage]
    pub struct Storage {
        /// A player's current day or week: the period, its quests done and its milestones
        /// claimed; written by the reports that complete a quest and by the claims. One slot a
        /// kind, reused by a later period's first quest done (no new key a day).
        pub periods: Map<(felt252, u8), MilestonePeriod>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        MilestoneClaimed: MilestoneClaimed,
    }

    /// A milestone of a day (`kind` 1) or a week (2) claimed: `step` 0 or 1; `balance`, the
    /// player's cobbles after it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct MilestoneClaimed {
        #[key]
        pub player_id: felt252,
        pub kind: u8,
        pub period: u64,
        pub step: u8,
        pub cobbles: u32,
        pub balance: u64,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Purse: PursePort<TContractState>,
        impl Tutorial: TutorialPort<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// `count` quests done more in `player_id`'s day or week `period`: one read, one write.
        fn add_done(
            ref self: ComponentState<TContractState>,
            player_id: felt252,
            kind: u8,
            period: u64,
            count: u8,
        ) {
            let key = (player_id, kind);
            let mut entry = in_period(self.periods.read(key), period);
            entry.done = add_done(entry.done, count);
            self.periods.write(key, entry);
        }

        /// The caller claims milestone `step` of its day (`DAILY`) or week (`WEEKLY`) `period`,
        /// once: the quests done in it reach the milestone's count. One read of the kind's slot,
        /// one call (the purse); a day's milestone is the tutorial's step 7. A period the slot no
        /// longer holds (a later period's report completed a quest) has nothing done.
        fn claim(ref self: ComponentState<TContractState>, kind: u8, period: u64, step: u8) {
            let player_id: felt252 = get_caller_address().into();
            // [Check] A milestone, not claimed, reached: game-core's order
            let key = (player_id, kind);
            let mut entry = in_period(self.periods.read(key), period);
            let refused = milestone_refusal(kind, step, entry.done.into(), entry.claimed);
            assert(refused == 0, refused);
            let (_, cobbles) = milestone(kind, step).unwrap();
            // [Effect] Claimed
            entry.claimed = entry.claimed | milestone_bit(step);
            self.periods.write(key, entry);
            let mut contract = self.get_contract_mut();
            if kind == DAILY {
                Tutorial::reach(ref contract, player_id, STEP_MILESTONE);
            }
            // [Interaction] The cobbles, to the purse
            let balance = Purse::credit(ref contract, player_id, cobbles);
            self.emit(MilestoneClaimed { player_id, kind, period, step, cobbles, balance });
        }

        #[inline(always)]
        fn period(
            self: @ComponentState<TContractState>, player_id: felt252, kind: u8, period: u64,
        ) -> MilestonePeriod {
            in_period(self.periods.read((player_id, kind)), period)
        }
    }
}
