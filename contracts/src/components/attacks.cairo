//! Attacks component (#1190, B6; `docs/architecture/pvp-attacks.md`): the PvP attack v2, an
//! unbounded board round the defender's Town Hall, a deck of ceil(1.15 x S) tiles ordered by one
//! VRF word, each move played on the engine, stars at 80 / 90 / 100 % of the village's score. The
//! rules are `paved::attack::rules` (game-core's `rules/attack.ts`), the slot `attack::packing`.
//!
//! - `start(defender)`: two calls, the snapshot (`Snapshot`: the defender's active layout, or an
//!   NPC's Story level) then `Matchup.start` (the drawn match checked, started or cancelled); one
//!   VRF word (`Draw`) orders the deck (`DeckableComponent`); the board is laid on a new kept game
//!   of the engine (`Replay`, a library call);
//! - `play(discard, orientation, x, y)`: no call, one library call to the engine on the attack's
//!   game; the last move ends the attack;
//! - `surrender()`: ends the open attack at 0 stars;
//! - the end: one call, `Matchup.settle(attacker, stars)`, from which `Matchmaker` grants the
//! spoils
//!   and reports the missions.
//!
//! Ports: `Matchup`, `Snapshot` (remote in `Arena`), `Replay`, `Draw`, `Access` (local). Storage,
//! flat: `attack_slots`, `attack_defenders`, `npc_levels`, `matchmaker`, `village`, `story`.

#[starknet::component]
pub mod AttacksComponent {
    use core::num::traits::Zero;
    use paved::attack::errors;
    use paved::attack::packing::{Attack, pack, unpack};
    use paved::attack::rules::{
        STATUS_FINISHED, STATUS_OPEN, STATUS_SKIPPED, STATUS_SURRENDERED, VIEW, deck, stars,
    };
    use paved::components::deckable::DeckableComponent;
    use paved::components::deckable::DeckableComponent::InternalTrait as DeckableInternal;
    use paved::engine::{Board, BoardTile, ReplayMove};
    use paved::ports::access::AccessPort;
    use paved::ports::draw::DrawPort;
    use paved::ports::matchup::MatchupPort;
    use paved::ports::replay::ReplayPort;
    use paved::ports::snapshot::SnapshotPort;
    use paved::systems::matchmaker::MAX_NPC;
    use paved::systems::story::StoryLevel;
    use paved::village::packing::decode;
    use paved::village::rules::town_hall_board;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address};

    /// The kind of an attack's VRF draw (`paved::vrf::draw_salt`); the key is the attacker, the
    /// index the attack's number: one draw per attack, at its start.
    pub const ATTACK_KIND: felt252 = 'ATTACK';

    /// The Story level an NPC village is attacked on: `campaign` 0 for none.
    #[derive(Copy, Drop, Serde, Debug, PartialEq)]
    pub struct NpcLevel {
        pub campaign: u8,
        pub level: u8,
    }

    #[storage]
    pub struct Storage {
        /// An attacker's last attack (`attack::packing`).
        pub attack_slots: Map<ContractAddress, felt252>,
        /// An attacker's last defender.
        pub attack_defenders: Map<ContractAddress, ContractAddress>,
        /// The Story level of an NPC village (key its id): `campaign` [0, 8) · `level` [8, 16).
        pub npc_levels: Map<u8, u16>,
        /// The wiring (`set_wiring`).
        pub matchmaker: ContractAddress,
        pub village: ContractAddress,
        pub story: ContractAddress,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        WiringSet: WiringSet,
        NpcLevelSet: NpcLevelSet,
        AttackOpened: AttackOpened,
        AttackPlayed: AttackPlayed,
        AttackFinished: AttackFinished,
        AttackSkipped: AttackSkipped,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct WiringSet {
        pub matchmaker: ContractAddress,
        pub village: ContractAddress,
        pub story: ContractAddress,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct NpcLevelSet {
        #[key]
        pub npc_id: u8,
        pub campaign: u8,
        pub level: u8,
    }

    /// An attack started: its number, the defender (an NPC or a player), the offer fixed at the
    /// draw, the snapshot's score (the stars' target) and the tiles of its deck.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct AttackOpened {
        #[key]
        pub attacker: ContractAddress,
        #[key]
        pub defender: ContractAddress,
        pub id: u32,
        pub npc: bool,
        pub offer: u8,
        pub target: u32,
        pub tiles: u8,
    }

    /// Move `index` (from 0) of attack `id`: the tile discarded, or built turned to `orientation`
    /// at `(x, y)`; the running score after it. The replay's source, for the defender's log.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct AttackPlayed {
        #[key]
        pub attacker: ContractAddress,
        pub id: u32,
        pub index: u8,
        pub plan: u8,
        pub discard: bool,
        pub orientation: u8,
        pub x: u32,
        pub y: u32,
        pub score: u32,
    }

    /// An attack ended: its game, its score and stars (0 when surrendered), whether it was
    /// surrendered, and the crowns that moved (`Matchmaker`'s `CrownsSettled` has the counts).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct AttackFinished {
        #[key]
        pub attacker: ContractAddress,
        #[key]
        pub defender: ContractAddress,
        pub id: u32,
        pub game_id: u32,
        pub score: u32,
        pub stars: u8,
        pub surrendered: bool,
        pub gained: u32,
        pub lost: u32,
    }

    /// A start on a drawn opponent that cannot be attacked: its match cancelled in `Matchmaker`, so
    /// the next `search` is free.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct AttackSkipped {
        #[key]
        pub attacker: ContractAddress,
        #[key]
        pub defender: ContractAddress,
        pub id: u32,
    }

    /// What a start reads of its defender.
    #[derive(Drop)]
    struct Snapshot {
        playable: bool,
        plans: Array<u8>,
        slots: u8,
        target: u32,
        starter: BoardTile,
        placed: Span<BoardTile>,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Deck: DeckableComponent::HasComponent<TContractState>,
        impl Matchup: MatchupPort<TContractState>,
        impl Snapshots: SnapshotPort<TContractState>,
        impl Replay: ReplayPort<TContractState>,
        impl Draw: DrawPort<TContractState>,
        impl Access: AccessPort<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// Sets the wiring: the caller has checked the owner (or it is the constructor). None
        /// zero. Emits `WiringSet`.
        fn set_wiring(
            ref self: ComponentState<TContractState>,
            matchmaker: ContractAddress,
            village: ContractAddress,
            story: ContractAddress,
        ) {
            assert(
                matchmaker.is_non_zero() && village.is_non_zero() && story.is_non_zero(),
                errors::ZERO_ADDRESS,
            );
            self.matchmaker.write(matchmaker);
            self.village.write(village);
            self.story.write(story);
            self.emit(WiringSet { matchmaker, village, story });
        }

        /// Maps NPC village `npc_id` (1 to `MAX_NPC`) to Story level `level` of `campaign`; the
        /// owner only. `campaign` 0 removes it. Emits `NpcLevelSet`.
        fn set_npc_level(
            ref self: ComponentState<TContractState>, npc_id: u8, campaign: u8, level: u8,
        ) {
            Access::assert_owner(self.get_contract());
            assert(npc_id != 0 && npc_id <= MAX_NPC, errors::INVALID_NPC);
            let level = if campaign == 0 {
                0
            } else {
                level
            };
            self.npc_levels.write(npc_id, campaign.into() + level.into() * 0x100);
            self.emit(NpcLevelSet { npc_id, campaign, level });
        }

        /// The caller's attack on `defender`, the opponent it drew in `Matchmaker`.
        fn start(ref self: ComponentState<TContractState>, defender: ContractAddress) -> u32 {
            let attacker = get_caller_address();
            // [Check] One attack at a time
            let last = self.slot_of(attacker);
            assert(last.status != STATUS_OPEN, errors::ATTACK_OPEN);
            let id = last.id + 1;
            let npc = is_npc_address(defender);
            // [Interaction] The snapshot (the first call), then the match (the second): started,
            // or cancelled when the defender cannot be attacked
            let snapshot = self.snapshot(defender, npc);
            let mut contract = self.get_contract_mut();
            let matchmaker = self.matchmaker.read();
            let started = Matchup::start(
                ref contract, matchmaker, attacker, defender, snapshot.playable,
            );
            // [Interaction] The attack's one VRF word (consumed on a skip too: its transaction
            // requested it)
            let random = Draw::draw_random(ref contract, ATTACK_KIND, attacker.into(), id);
            let now = get_block_timestamp();
            if !started.started {
                let skipped = Attack {
                    id,
                    status: STATUS_SKIPPED,
                    defender,
                    npc,
                    target: 0,
                    game: 0,
                    size: 0,
                    played: 0,
                    started_at: now,
                    score: 0,
                    stars: 0,
                };
                self.write(attacker, skipped);
                self.emit(AttackSkipped { attacker, defender, id });
                return id;
            }
            // [Effect] The deck, ordered by the word; the board laid on a new kept game
            let plans = deck(snapshot.plans.span(), snapshot.slots, random);
            let size: u8 = plans.len().try_into().unwrap();
            let mut decks = get_dep_component_mut!(ref self, Deck);
            decks.load(attacker, id, plans.span());
            let board = Board {
                game_id: 0,
                player_id: attacker.into(),
                tile_limit: size.into() + 1,
                starter: snapshot.starter,
                placed: snapshot.placed,
                checked: true,
                fits: true,
                kept: true,
            };
            let game = Replay::replay(ref contract, board, array![].span()).game_id;
            let attack = Attack {
                id,
                status: STATUS_OPEN,
                defender,
                npc,
                target: snapshot.target,
                game,
                size,
                played: 0,
                started_at: now,
                score: 0,
                stars: 0,
            };
            self.write(attacker, attack);
            self
                .emit(
                    AttackOpened {
                        attacker,
                        defender,
                        id,
                        npc,
                        offer: started.offer,
                        target: snapshot.target,
                        tiles: size,
                    },
                );
            let mut decks = get_dep_component_mut!(ref self, Deck);
            decks.reveal_plans(attacker, id, plans.span(), 0, min_u8(VIEW, size));
            id
        }

        /// Plays the tile in hand of the caller's open attack: discarded, or built turned to
        /// `orientation` at `(x, y)` (the engine's checks). The last move ends the attack. Returns
        /// the stars once ended, 0 before.
        fn play(
            ref self: ComponentState<TContractState>,
            discard: bool,
            orientation: u8,
            x: u32,
            y: u32,
        ) -> u8 {
            let attacker = get_caller_address();
            // [Check] An open attack (its slot alone: the defender is read at the end)
            let mut attack = self.slot_of(attacker);
            assert(attack.status == STATUS_OPEN, errors::NO_ATTACK);
            let index = attack.played;
            let decks = get_dep_component!(@self, Deck);
            let plan = decks.plan_at(attacker, attack.id, index);
            // [Effect] The move on the engine, on the attack's game (the library call)
            let (orientation, x, y) = if discard {
                (0, 0, 0)
            } else {
                (orientation, x, y)
            };
            let board = Board {
                game_id: attack.game,
                player_id: attacker.into(),
                tile_limit: 0,
                starter: BoardTile { plan: 0, orientation: 0, x: 0, y: 0 },
                placed: array![].span(),
                checked: true,
                fits: true,
                kept: true,
            };
            let mut contract = self.get_contract_mut();
            let replayed = Replay::replay(
                ref contract, board, array![ReplayMove { plan, discard, orientation, x, y }].span(),
            );
            attack.played = index + 1;
            attack.score = replayed.score;
            self
                .emit(
                    AttackPlayed {
                        attacker,
                        id: attack.id,
                        index,
                        plan,
                        discard,
                        orientation,
                        x,
                        y,
                        score: replayed.score,
                    },
                );
            // The next tile in view, while the deck has one
            if attack.played < attack.size {
                self.attack_slots.write(attacker, pack(attack));
                let next = index + VIEW;
                if next < attack.size {
                    let mut decks = get_dep_component_mut!(ref self, Deck);
                    decks.reveal(attacker, attack.id, next);
                }
                return 0;
            }
            // [Effect] The last move: the stars from the running score; [Interaction] settled
            attack.status = STATUS_FINISHED;
            attack.stars = stars(attack.score, attack.target);
            attack.defender = self.attack_defenders.read(attacker);
            self.attack_slots.write(attacker, pack(attack));
            self.settle(attacker, attack, false);
            attack.stars
        }

        /// Ends the caller's open attack at 0 stars, its running score kept.
        fn surrender(ref self: ComponentState<TContractState>) {
            let attacker = get_caller_address();
            let mut attack = self.attack_of(attacker);
            assert(attack.status == STATUS_OPEN, errors::NO_ATTACK);
            attack.status = STATUS_SURRENDERED;
            attack.stars = 0;
            self.attack_slots.write(attacker, pack(attack));
            self.settle(attacker, attack, true);
        }

        fn attack_of(self: @ComponentState<TContractState>, attacker: ContractAddress) -> Attack {
            unpack(self.attack_slots.read(attacker), self.attack_defenders.read(attacker))
        }

        /// `attacker`'s last attack, its slot alone (its defender zero): one read.
        fn slot_of(self: @ComponentState<TContractState>, attacker: ContractAddress) -> Attack {
            unpack(self.attack_slots.read(attacker), Zero::zero())
        }

        fn npc_level(self: @ComponentState<TContractState>, npc_id: u8) -> NpcLevel {
            let word = self.npc_levels.read(npc_id);
            NpcLevel {
                campaign: (word & 0xff).try_into().unwrap(),
                level: (word / 0x100).try_into().unwrap(),
            }
        }

        /// The tiles in `attacker`'s view: the tile in hand and the next two of its open attack
        /// (empty: none open).
        fn queue(self: @ComponentState<TContractState>, attacker: ContractAddress) -> Array<u8> {
            let attack = self.slot_of(attacker);
            if attack.status != STATUS_OPEN {
                return array![];
            }
            let to = min_u8(attack.played + VIEW, attack.size);
            get_dep_component!(self, Deck).plans(attacker, attack.id, attack.played, to)
        }

        fn wiring(
            self: @ComponentState<TContractState>,
        ) -> (ContractAddress, ContractAddress, ContractAddress) {
            (self.matchmaker.read(), self.village.read(), self.story.read())
        }
    }

    #[generate_trait]
    impl PrivateImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Matchup: MatchupPort<TContractState>,
        impl Snapshots: SnapshotPort<TContractState>,
        +Drop<TContractState>,
    > of PrivateTrait<TContractState> {
        /// The defender as the attack copies it, one call: a player's active layout (its plans,
        /// slots and score round the Town Hall; playable once a layout is saved), or an NPC's
        /// Story level (its plans, starter, placed tiles and target; playable once mapped to a
        /// level that exists). An NPC with no level makes no call.
        fn snapshot(
            self: @ComponentState<TContractState>, defender: ContractAddress, npc: bool,
        ) -> Snapshot {
            let contract = self.get_contract();
            if npc {
                let npc_id: felt252 = defender.into();
                let word = self.npc_levels.read(npc_id.try_into().unwrap());
                let campaign: u8 = (word & 0xff).try_into().unwrap();
                if campaign == 0 {
                    return Snapshot {
                        playable: false,
                        plans: array![],
                        slots: 0,
                        target: 0,
                        starter: BoardTile { plan: 0, orientation: 0, x: 0, y: 0 },
                        placed: array![].span(),
                    };
                }
                let StoryLevel {
                    plans, starter, placed: tiles, target,
                } =
                    Snapshots::level(
                        contract, self.story.read(), campaign, (word / 0x100).try_into().unwrap(),
                    );
                let mut placed: Array<BoardTile> = array![];
                for tile in tiles {
                    placed
                        .append(
                            BoardTile {
                                plan: tile.plan,
                                orientation: tile.orientation,
                                x: tile.x,
                                y: tile.y,
                            },
                        );
                }
                return Snapshot {
                    playable: target != 0,
                    plans,
                    slots: 0,
                    target,
                    starter: BoardTile {
                        plan: starter.plan,
                        orientation: starter.orientation,
                        x: starter.x,
                        y: starter.y,
                    },
                    placed: placed.span(),
                };
            }
            let layout = Snapshots::layout(contract, self.village.read(), defender.into());
            let mut plans: Array<u8> = array![];
            for tile in decode(layout.packed) {
                plans.append(tile.plan);
            }
            let (starter, placed) = town_hall_board();
            Snapshot {
                playable: layout.slots != 0,
                plans,
                slots: layout.slots,
                target: layout.score,
                starter,
                placed,
            }
        }

        /// Settles an ended attack in `Matchmaker` at its stars, the one call of the end. Emits
        /// `AttackFinished`.
        fn settle(
            ref self: ComponentState<TContractState>,
            attacker: ContractAddress,
            attack: Attack,
            surrendered: bool,
        ) {
            let matchmaker = self.matchmaker.read();
            let mut contract = self.get_contract_mut();
            let outcome = Matchup::settle(ref contract, matchmaker, attacker, attack.stars);
            self
                .emit(
                    AttackFinished {
                        attacker,
                        defender: attack.defender,
                        id: attack.id,
                        game_id: attack.game,
                        score: attack.score,
                        stars: attack.stars,
                        surrendered,
                        gained: outcome.gained,
                        lost: outcome.lost,
                    },
                );
        }

        fn write(
            ref self: ComponentState<TContractState>, attacker: ContractAddress, attack: Attack,
        ) {
            self.attack_slots.write(attacker, pack(attack));
            self.attack_defenders.write(attacker, attack.defender);
        }
    }

    /// Whether `village` is an NPC's address (1 to `MAX_NPC`), as `Matchmaker` reads it.
    pub fn is_npc_address(village: ContractAddress) -> bool {
        let address: felt252 = village.into();
        let address: u256 = address.into();
        address != 0 && address <= MAX_NPC.into()
    }

    fn min_u8(a: u8, b: u8) -> u8 {
        if a < b {
            a
        } else {
            b
        }
    }
}
