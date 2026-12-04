//! Tutorial component (#1191, B7; `docs/architecture/quests.md`, "As built: milestones and the
//! tutorial on chain"): the tutorial's eight steps (game-core's `rules/tutorial.ts`). A player's
//! steps claimed and steps known completed are one slot. The features that hold a step's action
//! mark it here once in a life (`reach`, the `Tutorial` port's local side: an attack settled or
//! won, a day's milestone claimed); the claim reads the rest where it lives: the lifetime games
//! (`Games` port), `Village`'s and `Account`'s facts (`Facts` port, each a view; `Account`'s with
//! the credit, at one address read once). The rules are `paved::missions::tutorial`.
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

        /// The caller claims step `step` (1 to 8), once, as game-core's `tutorialStepRefusal`:
        /// not claimed, and steps 1 to `step` completed, whenever their action was done; no
        /// earlier step's claim is needed. The facts it needs and does not know yet are read where
        /// they live (#1191, proposal 3: "one view call at the claim, paid once in a player's
        /// life"), then kept: the lifetime games (no call), `Village`'s view, `Account`'s view.
        /// `Account` is the purse too: its view and the credit are two calls at one address, read
        /// once (#1178's gas rule 8). One write of the slot (gas rule 1).
        ///
        /// Calls: one (the purse) when the facts are known, two when one holder's are not, three
        /// once in a player's life when a step from 5 on is the first claim to need both
        /// `Village`'s and `Account`'s.
        fn claim(ref self: ComponentState<TContractState>, step: u8) {
            let player_id: felt252 = get_caller_address().into();
            let mut tutorial = self.tutorials.read(player_id);
            let cobbles = step_cobbles(step).expect(errors::NO_STEP);
            // [Check] Not claimed (the refusal says it in game-core's order)
            let claimed = tutorial.claimed;
            assert(claimed & step_bit(step) == 0, refusal(step, tutorial.reached, claimed));
            // [Check] The facts the claim needs and the slot does not hold: the games (local),
            // `Village`'s (a view)
            let need = needed(step);
            if need & STEP_CHALLENGE & ~tutorial.reached != 0
                && Games::games(self.get_contract(), player_id) != 0 {
                tutorial.reached = tutorial.reached | STEP_CHALLENGE;
            }
            if need & VILLAGE_STEPS & ~tutorial.reached != 0 {
                let facts = Facts::village_facts(self.get_contract(), player_id);
                tutorial.reached = tutorial.reached | steps_of(facts);
            }
            let mut contract = self.get_contract_mut();
            let balance = if need & ACCOUNT_STEPS & ~tutorial.reached != 0 {
                // `Account`'s facts by its view, then the credit, its address read once. The check
                // follows them and reverts the whole claim, the credit included, when a step is
                // short; the slot's one write comes last. `Account` is the deployment's own purse:
                // its view and its credit make no call, so nothing re-enters this claim first.
                let (balance, facts) = Facts::account_facts_credit(
                    ref contract, player_id, cobbles,
                );
                tutorial.reached = tutorial.reached | steps_of(facts);
                // [Check] Steps 1 to `step` completed
                let refused = refusal(step, tutorial.reached, claimed);
                assert(refused == 0, refused);
                // [Effect] Claimed, the facts read kept: the slot's one write
                tutorial.claimed = claimed | step_bit(step);
                self.tutorials.write(player_id, tutorial);
                balance
            } else {
                // [Check] Steps 1 to `step` completed
                let refused = refusal(step, tutorial.reached, claimed);
                assert(refused == 0, refused);
                // [Effect] Claimed, the facts read kept: the slot's one write
                tutorial.claimed = claimed | step_bit(step);
                self.tutorials.write(player_id, tutorial);
                // [Interaction] The cobbles, to the purse
                Purse::credit(ref contract, player_id, cobbles)
            };
            self.emit(TutorialStepClaimed { player_id, step, cobbles, balance });
        }

        #[inline(always)]
        fn tutorial(self: @ComponentState<TContractState>, player_id: felt252) -> Tutorial {
            self.tutorials.read(player_id)
        }
    }
}
