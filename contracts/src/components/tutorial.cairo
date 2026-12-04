//! Tutorial component (#1191, B7; `docs/architecture/quests.md`, "As built: milestones and the
//! tutorial on chain"): the tutorial's eight steps (game-core's `rules/tutorial.ts`). A player's
//! steps claimed and steps known completed are one slot. The features that hold a step's action
//! mark it here once in a life (`reach`, the `Tutorial` port's local side: an attack settled or
//! won, a day's milestone claimed); the claim reads the rest where it lives: the lifetime games
//! (`Games` port), `Village`'s or `Account`'s facts (`Facts` port, one view; at most two calls with
//! the credit). The rules are `paved::missions::tutorial`.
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
        /// kept: the lifetime games (no call), else one view (#1191, proposal 3: "one view call
        /// at the claim, paid once in a player's life"), `Village`'s or `Account`'s; then the
        /// purse. At most two calls (#1191's constraint), one write of the slot (#1178's gas rule
        /// 1), before the purse's call.
        ///
        /// A claim that needs both views' facts unknown (a step from 5 on, step 1's layout never
        /// read) reads `Village`'s only, so it is refused until a claim of step 1 to 4 has kept it
        /// (reported against game-core, which counts it at once).
        fn claim(ref self: ComponentState<TContractState>, step: u8) {
            let player_id: felt252 = get_caller_address().into();
            let mut tutorial = self.tutorials.read(player_id);
            let cobbles = step_cobbles(step).expect(errors::NO_STEP);
            // [Check] Not claimed (the refusal says it in game-core's order)
            let claimed = tutorial.claimed;
            assert(claimed & step_bit(step) == 0, refusal(step, tutorial.reached, claimed));
            // [Check] The facts the claim needs and the slot does not hold: the games (local),
            // then one view, `Village`'s (the earlier step) or else `Account`'s
            let need = needed(step);
            if need & STEP_CHALLENGE & ~tutorial.reached != 0
                && Games::games(self.get_contract(), player_id) != 0 {
                tutorial.reached = tutorial.reached | STEP_CHALLENGE;
            }
            if need & VILLAGE_STEPS & ~tutorial.reached != 0 {
                let facts = Facts::village_facts(self.get_contract(), player_id);
                tutorial.reached = tutorial.reached | steps_of(facts);
            } else if need & ACCOUNT_STEPS & ~tutorial.reached != 0 {
                let facts = Facts::account_facts(self.get_contract(), player_id);
                tutorial.reached = tutorial.reached | steps_of(facts);
            }
            // [Check] Steps 1 to `step` completed
            let refused = refusal(step, tutorial.reached, claimed);
            assert(refused == 0, refused);
            // [Effect] Claimed, the facts read kept: the slot's one write
            tutorial.claimed = claimed | step_bit(step);
            self.tutorials.write(player_id, tutorial);
            // [Interaction] The cobbles, to the purse
            let mut contract = self.get_contract_mut();
            let balance = Purse::credit(ref contract, player_id, cobbles);
            self.emit(TutorialStepClaimed { player_id, step, cobbles, balance });
        }

        #[inline(always)]
        fn tutorial(self: @ComponentState<TContractState>, player_id: felt252) -> Tutorial {
            self.tutorials.read(player_id)
        }
    }
}
