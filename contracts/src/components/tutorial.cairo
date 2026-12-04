//! Tutorial component (#1191, B7; `docs/architecture/quests.md`, "As built: milestones and the
//! tutorial on chain"): the tutorial's eight steps (game-core's `rules/tutorial.ts`). A player's
//! steps claimed and steps known completed are one slot. The features that hold a step's action
//! mark it here once in a life (`reach`, the `Tutorial` port's local side: an attack settled or
//! won, a day's milestone claimed); the claim reads the rest where it lives: the lifetime games
//! (`Games` port), `Village`'s and `Account`'s facts (`Facts` port, at most two calls with the
//! credit). The rules are `paved::missions::tutorial`.
//!
//! Storage, flat: `tutorials` (key `player_id`, `Tutorial`). Event: `TutorialStepClaimed`.

#[starknet::component]
pub mod TutorialComponent {
    use paved::missions::tutorial::{
        ACCOUNT_STEPS, STEP_CHALLENGE, Tutorial, TutorialPacking, VILLAGE_STEPS, errors, needed,
        refusal, step_bit, step_cobbles, steps_of,
    };
    use paved::ports::facts::FactsPort;
    use paved::ports::purse::PursePort;
    use paved::ports::tutorial::GamesPort;
    use starknet::get_caller_address;
    use starknet::storage::{Map, StorageMapReadAccess, StorageMapWriteAccess};

    #[storage]
    pub struct Storage {
        /// A player's tutorial: the steps claimed and the steps known completed; written by the
        /// claims, and once each by the actions told through `reach` (steps 3, 4 and 7).
        pub tutorials: Map<felt252, Tutorial>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        TutorialStepClaimed: TutorialStepClaimed,
    }

    /// A step of the tutorial claimed (1 to 8).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct TutorialStepClaimed {
        #[key]
        pub player_id: felt252,
        pub step: u8,
        pub cobbles: u32,
        pub balance: u64,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Purse: PursePort<TContractState>,
        impl Facts: FactsPort<TContractState>,
        impl Games: GamesPort<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// Adds `steps` to the steps known completed of `player_id`; writes only when one is new.
        fn reach(ref self: ComponentState<TContractState>, player_id: felt252, steps: u8) {
            let mut tutorial = self.tutorials.read(player_id);
            if tutorial.reached & steps != steps {
                tutorial.reached = tutorial.reached | steps;
                self.tutorials.write(player_id, tutorial);
            }
        }

        /// The caller claims step `step` (1 to 8), once: steps 1 to `step` completed, whenever
        /// their action was done. The facts it does not know yet are read where they live, then
        /// kept: the lifetime games (no call), `Village` (a view) and `Account` (with the credit);
        /// at most two calls.
        fn claim(ref self: ComponentState<TContractState>, step: u8) {
            let player_id: felt252 = get_caller_address().into();
            let mut tutorial = self.tutorials.read(player_id);
            let cobbles = step_cobbles(step).expect(errors::NO_STEP);
            // [Check] Not claimed (the refusal says it in game-core's order)
            let claimed = tutorial.claimed;
            assert(claimed & step_bit(step) == 0, refusal(step, tutorial.reached, claimed));
            // [Check] The facts the claim needs and the slot does not hold: the games, then
            // `Village`'s
            let need = needed(step);
            if need & STEP_CHALLENGE & ~tutorial.reached != 0
                && Games::games(self.get_contract(), player_id) != 0 {
                tutorial.reached = tutorial.reached | STEP_CHALLENGE;
            }
            if need & VILLAGE_STEPS & ~tutorial.reached != 0 {
                let facts = Facts::village_facts(self.get_contract(), player_id);
                tutorial.reached = tutorial.reached | steps_of(facts);
            }
            let ask_account = need & ACCOUNT_STEPS & ~tutorial.reached != 0;
            tutorial.claimed = claimed | step_bit(step);
            // The slot is written once (#1178's gas rule 1). With no `Account` fact to fetch:
            // before the call (the purse), checks, effect, interaction. With one: after the call
            // that returns the facts with the credit; `credit_facts` is `Account`'s, a
            // reporter-only entry point that reads and writes the purse's slot and makes no call,
            // so nothing re-enters this claim between the call and the write.
            let mut contract = self.get_contract_mut();
            let balance = if ask_account {
                let (balance, facts) = Facts::credit_facts(ref contract, player_id, cobbles);
                tutorial.reached = tutorial.reached | steps_of(facts);
                self.tutorials.write(player_id, tutorial);
                balance
            } else {
                self.tutorials.write(player_id, tutorial);
                Purse::credit(ref contract, player_id, cobbles)
            };
            // [Check] Steps 1 to `step` completed: a refusal reverts the whole claim, the credit
            // and the write included
            let refused = refusal(step, tutorial.reached, claimed);
            assert(refused == 0, refused);
            self.emit(TutorialStepClaimed { player_id, step, cobbles, balance });
        }

        #[inline(always)]
        fn tutorial(self: @ComponentState<TContractState>, player_id: felt252) -> Tutorial {
            self.tutorials.read(player_id)
        }
    }
}
