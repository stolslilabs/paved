//! The PvP attack v2 (`components/attacks.cairo`, `systems/arena.cairo`,
//! `docs/architecture/pvp-attacks.md`, #1190): the rules against game-core's
//! (`contracts/fixtures/attack.json`: the deck from a random word, the stars, attacks played round
//! the Town Hall), the start on the opponent drawn in `Matchmaker` (the snapshot, the shield, the
//! hold, the deck from the VRF word, a skip), each move on the engine, the end (the stars, the
//! crowns, the spoils in `Account`, the missions in `Missions`), a surrender, the NPC villages on
//! their Story level, the calls counted, the storage pinned by name, and the pieces alone.
//!
//! The VRF component refuses a second draw in one transaction by its hash, so each start runs under
//! its own cheated hash (`tx`).

use core::num::traits::Zero;
use core::poseidon::poseidon_hash_span;
use paved::attack::packing::{Attack, pack, unpack};
use paved::attack::rules::{
    STATUS_FINISHED, STATUS_OPEN, STATUS_SKIPPED, STATUS_SURRENDERED, base_plan_of_card, deck,
    deck_size, spoils, stars,
};
use paved::chests::rules::copies as base_copies;
use paved::components::attacks::AttacksComponent::{
    AttackFinished, AttackOpened, AttackPlayed, AttackSkipped, Event as AttacksEvent,
};
use paved::components::crownable::{ICrownableDispatcher, ICrownableDispatcherTrait};
use paved::components::deckable::DeckableComponent::{Event as DeckEvent, TileDrawn};
use paved::components::shieldable::{
    INITIAL_SHIELD, IShieldableDispatcher, IShieldableDispatcherTrait,
};
use paved::constants::CENTER;
use paved::estate::inventory::{copies, locate};
use paved::estate::rules::hall_byte;
use paved::level::curve::XP_ATTACK;
use paved::matchmaker::crowns::{Settlement, cost_of, offer_of, prize_of};
use paved::mocks::vrf::MockVrfProvider::MOCK_TAG;
use paved::ports::herald::{
    FLAG_UNCOUNTED, IHeraldDispatcher, IHeraldDispatcherTrait, MODE_ATTACK, Outcome, OutcomeTrait,
};
use paved::ports::spoils::Spoils;
use paved::systems::account::{IAccountDispatcher, IAccountDispatcherTrait, Purse, PursePacking};
use paved::systems::arena::Arena::Event as ArenaEvent;
use paved::systems::arena::{
    ATTACK_KIND, IArenaAdminDispatcher, IArenaAdminDispatcherTrait, IArenaAdminSafeDispatcher,
    IArenaAdminSafeDispatcherTrait, IArenaDispatcher, IArenaDispatcherTrait, IArenaSafeDispatcher,
    IArenaSafeDispatcherTrait, NpcLevel,
};
use paved::systems::matchmaker::{
    IMatchmakerAdminDispatcher, IMatchmakerAdminDispatcherTrait, IMatchmakerDispatcher,
    IMatchmakerDispatcherTrait, IMatchmakerSafeDispatcher, IMatchmakerSafeDispatcherTrait, Match,
};
use paved::systems::missions::{
    DAILY, DAY, IMissionsDispatcher, IMissionsDispatcherTrait, IMissionsLeagueDispatcher,
    IMissionsLeagueDispatcherTrait, PvpProgress,
};
use paved::systems::story::{IStoryDispatcher, IStoryDispatcherTrait, StoryTile};
use paved::systems::village::{IVillageDispatcher, IVillageDispatcherTrait, Layout};
use paved::tests::ledger::deploy_ledger;
use paved::tests::setup::setup::engine_class;
use paved::village::packing::{LayoutTile, ORIGIN, encode};
use paved::village::rules::absolute;
use paved::vrf::draw_salt;
use snforge_std::fs::{FileParser, FileTrait};
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, declare, load,
    map_entry_address, mock_call, spy_events, start_cheat_block_timestamp_global,
    start_cheat_caller_address, start_cheat_transaction_hash_global, stop_cheat_caller_address,
    store,
};
use starknet::ContractAddress;

const START: u64 = 1_800_000_000;

fn OWNER() -> ContractAddress {
    'OWNER'.try_into().unwrap()
}

fn OPERATOR() -> ContractAddress {
    'OPERATOR'.try_into().unwrap()
}

fn ALICE() -> ContractAddress {
    'ALICE'.try_into().unwrap()
}

fn BOB() -> ContractAddress {
    'BOB'.try_into().unwrap()
}

fn CAROL() -> ContractAddress {
    'CAROL'.try_into().unwrap()
}

fn ANYONE() -> ContractAddress {
    'ANYONE'.try_into().unwrap()
}

fn NPC_1() -> ContractAddress {
    1.try_into().unwrap()
}

#[derive(Copy, Drop)]
struct World {
    arena: IArenaDispatcher,
    admin: IArenaAdminDispatcher,
    matchmaker: IMatchmakerDispatcher,
    crowns: ICrownableDispatcher,
    village: IVillageDispatcher,
    story: IStoryDispatcher,
    missions: ContractAddress,
    account: ContractAddress,
    provider: ContractAddress,
}

fn deploy(name: ByteArray, calldata: Array<felt252>) -> ContractAddress {
    let class = declare(name).unwrap().contract_class();
    let (address, _) = class.deploy(@calldata).unwrap();
    address
}

/// Every system an attack touches, wired as the deployment will: `Arena` an operator of
/// `Matchmaker`; `Matchmaker` a reporter of `Missions` (the `Herald`) and of `Account` (the
/// `Spoils`) and a spender of `Account` ("Next"); `Village`, `Story` and `Arena` on the `Engine`
/// class; `OPERATOR` joins the villages. No village yet.
fn world() -> World {
    start_cheat_block_timestamp_global(START);
    let (missions, account) = deploy_ledger();
    let provider = deploy("MockVrfProvider", array![]);
    let village = deploy("Village", array![OWNER().into(), account.into(), engine_class()]);
    let matchmaker = deploy(
        "Matchmaker", array![OWNER().into(), missions.into(), account.into(), provider.into()],
    );
    let story = deploy("Story", array![OWNER().into(), missions.into(), engine_class()]);
    let arena = deploy(
        "Arena",
        array![
            OWNER().into(), matchmaker.into(), village.into(), story.into(), provider.into(),
            engine_class(),
        ],
    );
    start_cheat_caller_address(matchmaker, OWNER());
    let mm_admin = IMatchmakerAdminDispatcher { contract_address: matchmaker };
    mm_admin.set_operator(OPERATOR(), true);
    mm_admin.set_operator(arena, true);
    stop_cheat_caller_address(matchmaker);
    start_cheat_caller_address(missions, OWNER());
    IMissionsDispatcher { contract_address: missions }.set_reporter(matchmaker, true);
    stop_cheat_caller_address(missions);
    start_cheat_caller_address(account, OWNER());
    IAccountDispatcher { contract_address: account }.set_spender(matchmaker, true);
    IAccountDispatcher { contract_address: account }.set_reporter(matchmaker, true);
    stop_cheat_caller_address(account);
    World {
        arena: IArenaDispatcher { contract_address: arena },
        admin: IArenaAdminDispatcher { contract_address: arena },
        matchmaker: IMatchmakerDispatcher { contract_address: matchmaker },
        crowns: ICrownableDispatcher { contract_address: matchmaker },
        village: IVillageDispatcher { contract_address: village },
        story: IStoryDispatcher { contract_address: story },
        missions,
        account,
        provider,
    }
}

/// A coordinate relative to the Town Hall's south-west cell, in the game's.
fn at(d: i32) -> u32 {
    if d >= 0 {
        CENTER + d.try_into().unwrap()
    } else {
        CENTER - (-d).try_into().unwrap()
    }
}

/// The unit of the stock's counter of plan 17 (`SFRFRFRFR`, a stop with a road on each side).
fn stops(n: u16) -> felt252 {
    copies(n, locate(17).unwrap().1)
}

/// Founds `player`'s village as `Account.found` leaves it, at Town Hall `level`, its inventory
/// `page` (written in `Account`'s storage): no layout saved yet.
fn found_with(world: World, player: ContractAddress, level: u8, page: felt252) {
    let purse = Purse { cobbles: 0, xp: 0, estate: hall_byte(level, 0), shop: 0 };
    let slot = map_entry_address(selector!("accounts"), array![player.into()].span());
    store(world.account, slot, array![PursePacking::pack(purse)].span());
    let stock = map_entry_address(selector!("stock"), array![player.into(), 0].span());
    store(world.account, stock, array![page].span());
}

fn found(world: World, player: ContractAddress) {
    found_with(world, player, 1, stops(30) + copies(30, locate(10).unwrap().1));
}

/// A tile of a layout at `(x, y)` relative to the Town Hall.
fn cell(plan: u8, orientation: u8, x: i32, y: i32) -> LayoutTile {
    let origin: i32 = ORIGIN.into();
    LayoutTile {
        plan, orientation, x: (origin + x).try_into().unwrap(), y: (origin + y).try_into().unwrap(),
    }
}

/// Saves `tiles` (in the canonical order) as `player`'s layout in slot 0, the active one.
fn save(world: World, player: ContractAddress, tiles: Array<LayoutTile>) {
    start_cheat_caller_address(world.village.contract_address, player);
    world.village.save_layout(0, encode(tiles.span()).span());
    stop_cheat_caller_address(world.village.contract_address);
}

/// Bob's layout: a stop south of the Town Hall's south-east cell and one west of its north-west
/// cell, each closing one of the Town Hall's roads.
fn two_stops() -> Array<LayoutTile> {
    array![cell(17, 1, 1, -1), cell(17, 1, -1, 1)]
}

/// Runs what follows in the transaction `hash`.
fn tx(hash: felt252) {
    start_cheat_transaction_hash_global(hash);
}

fn join(world: World, player: ContractAddress) {
    let address = world.matchmaker.contract_address;
    start_cheat_caller_address(address, OPERATOR());
    world.matchmaker.join(player);
    stop_cheat_caller_address(address);
}

fn set_crowns(world: World, player: ContractAddress, crowns: u32) {
    let address = world.matchmaker.contract_address;
    start_cheat_caller_address(address, OPERATOR());
    world.matchmaker.set_crowns(player, crowns);
    stop_cheat_caller_address(address);
}

fn search(world: World, player: ContractAddress, hash: felt252) -> ContractAddress {
    tx(hash);
    let address = world.matchmaker.contract_address;
    start_cheat_caller_address(address, player);
    let opponent = world.matchmaker.search();
    stop_cheat_caller_address(address);
    opponent
}

/// Alice's start on `defender`, in the transaction `hash`.
fn start_on(world: World, defender: ContractAddress, hash: felt252) -> u32 {
    tx(hash);
    start_cheat_caller_address(world.arena.contract_address, ALICE());
    let id = world.arena.start(defender);
    stop_cheat_caller_address(world.arena.contract_address);
    id
}

fn play(world: World, orientation: u8, x: i32, y: i32) -> u8 {
    start_cheat_caller_address(world.arena.contract_address, ALICE());
    let stars = world.arena.play(false, orientation, at(x), at(y));
    stop_cheat_caller_address(world.arena.contract_address);
    stars
}

fn discard(world: World) -> u8 {
    start_cheat_caller_address(world.arena.contract_address, ALICE());
    let stars = world.arena.play(true, 0, 0, 0);
    stop_cheat_caller_address(world.arena.contract_address);
    stars
}

fn surrender(world: World) {
    start_cheat_caller_address(world.arena.contract_address, ALICE());
    world.arena.surrender();
    stop_cheat_caller_address(world.arena.contract_address);
}

fn safe(world: World) -> IArenaSafeDispatcher {
    IArenaSafeDispatcher { contract_address: world.arena.contract_address }
}

/// What the mock's first consume of a transaction gives `consumer` for `salt`.
fn mock_random(salt: felt252, consumer: ContractAddress) -> felt252 {
    let chain_id = starknet::get_tx_info().unbox().chain_id;
    let seed = poseidon_hash_span(array![salt, consumer.into(), chain_id].span());
    let random = poseidon_hash_span(array![seed, MOCK_TAG].span());
    poseidon_hash_span(array![random, 0].span())
}

/// The VRF word of Alice's attack `id` on `arena`.
fn attack_random(arena: ContractAddress, id: u32) -> felt252 {
    mock_random(draw_salt(ATTACK_KIND, ALICE().into(), id), arena)
}

/// Writes `plans` as the deck of Alice's open attack, and `target` as its target: a test's own
/// deck, so its moves do not depend on the VRF word (the deck from the word is tested apart).
fn force(world: World, plans: Span<u8>, target: u32) {
    let arena = world.arena.contract_address;
    let alice: felt252 = ALICE().into();
    let mut attack = world.arena.attack(ALICE());
    let mut page: felt252 = 0;
    let mut word: felt252 = 0;
    let mut unit: felt252 = 1;
    let mut index: u32 = 0;
    for plan in plans {
        word += (*plan).into() * unit;
        unit *= 0x100;
        index += 1;
        if index % 31 == 0 || index == plans.len() {
            let key = array![alice, attack.id.into(), page];
            store(
                arena, map_entry_address(selector!("deck_plans"), key.span()), array![word].span(),
            );
            page += 1;
            word = 0;
            unit = 1;
        }
    }
    attack.size = plans.len().try_into().unwrap();
    attack.target = target;
    let slot = map_entry_address(selector!("attack_slots"), array![alice].span());
    store(arena, slot, array![pack(attack)].span());
}

/// Alice and Bob in the pool at `crowns` each (their initial shields over); Bob's village founded
/// with `two_stops`, at Town Hall level 1 (9 slots).
fn duel(crowns: u32) -> World {
    let world = world();
    join(world, ALICE());
    join(world, BOB());
    start_cheat_block_timestamp_global(START + INITIAL_SHIELD);
    assert_eq!(world.matchmaker.release_shields(2), 2);
    set_crowns(world, ALICE(), crowns);
    set_crowns(world, BOB(), crowns);
    found(world, BOB());
    save(world, BOB(), two_stops());
    world
}

/// `duel(1000)`, Bob drawn by Alice and her attack started; its deck forced to Bob's two stops,
/// its target Bob's score.
fn started() -> World {
    let world = duel(1000);
    assert(search(world, ALICE(), 'S1') == BOB(), 'Bob not drawn');
    assert_eq!(start_on(world, BOB(), 'A0'), 1);
    let target = world.village.active_layout(BOB().into()).score;
    force(world, array![17, 17].span(), target);
    world
}

// The rules (`paved::attack::rules`)

#[test]
fn test_deck_size_is_115_percent_rounded_up() {
    assert_eq!(deck_size(0), 0);
    assert_eq!(deck_size(1), 2);
    assert_eq!(deck_size(9), 11);
    assert_eq!(deck_size(20), 23);
    assert_eq!(deck_size(27), 32);
}

#[test]
fn test_base_plan_of_card_walks_the_base_deck() {
    let mut card: u8 = 0;
    let mut plan: u8 = 1;
    while plan <= 19 {
        let mut n = base_copies(plan);
        while n != 0 {
            assert_eq!(base_plan_of_card(card), plan);
            card += 1;
            n -= 1;
        }
        plan += 1;
    }
    assert_eq!(card, 72);
}

#[test]
fn test_stars_at_the_thresholds() {
    assert_eq!(stars(79, 100), 0);
    assert_eq!(stars(80, 100), 1);
    assert_eq!(stars(89, 100), 1);
    assert_eq!(stars(90, 100), 2);
    assert_eq!(stars(99, 100), 2);
    assert_eq!(stars(100, 100), 3);
    assert_eq!(stars(0, 0), 0);
    assert_eq!(stars(1, 0), 3);
    // 80 % of 1,001 is 800.8: 800 is short
    assert_eq!(stars(800, 1001), 0);
    assert_eq!(stars(801, 1001), 1);
    assert_eq!(stars(0xffffffff, 0xffffffff), 3);
}

#[test]
fn test_spoils_of_the_stars() {
    assert_eq!(spoils(0, 9), Default::default());
    assert_eq!(spoils(1, 9), Spoils { xp: 5, chest: 1, source: XP_ATTACK, league: 9, cobbles: 0 });
    assert_eq!(spoils(2, 0), Spoils { xp: 10, chest: 2, source: XP_ATTACK, league: 0, cobbles: 0 });
    assert_eq!(
        spoils(3, 22), Spoils { xp: 20, chest: 3, source: XP_ATTACK, league: 22, cobbles: 0 },
    );
}

/// A deck holds every plan of the defender once more than any extra could explain, has its size,
/// and holds only plans of the base deck.
#[test]
#[fuzzer(runs: 32, seed: 1190)]
fn test_deck_keeps_the_plans_and_its_size(random: felt252, slots: u8, a: u8, b: u8) {
    let slots = slots % 28;
    let plans = array![a % 19 + 1, b % 19 + 1, 17];
    let out = deck(plans.span(), slots, random);
    let size = if deck_size(slots) > 3 {
        deck_size(slots)
    } else {
        3
    };
    assert_eq!(out.len(), size);
    let mut seen_17: u32 = 0;
    for plan in out.span() {
        assert(*plan >= 1 && *plan <= 19, 'Deck: not a plan');
        if *plan == 17 {
            seen_17 += 1;
        }
    }
    assert(seen_17 >= 1, 'Deck: a plan lost');
}

#[test]
#[should_panic(expected: 'Attack: deck too large')]
fn test_deck_above_the_most_fails() {
    let mut plans: Array<u8> = array![];
    let mut i: u32 = 0;
    while i != 100 {
        plans.append(1);
        i += 1;
    }
    deck(plans.span(), 0, 1);
}

#[test]
#[fuzzer(runs: 32, seed: 1190)]
fn test_attack_packing_round_trips(
    id: u32, target: u32, game: u32, size: u8, played: u8, at: u64, score: u32, stars: u8,
) {
    let attack = Attack {
        id,
        status: STATUS_OPEN,
        defender: BOB(),
        npc: id % 2 == 0,
        target,
        game,
        size,
        played,
        started_at: at,
        score,
        stars,
    };
    assert_eq!(unpack(pack(attack), BOB()), attack);
}

// Parity with game-core (`contracts/fixtures/attack.json`,
// `packages/game-core/scripts/attack-fixture.ts`): its keys in alphabetical order (`read_json`),
// an array of arrays flattened (no inner length)

#[derive(Drop, Serde)]
struct AttackFixture {
    attacks: Array<u32>,
    deck_percent: u32,
    decks: Array<u32>,
    origin: u32,
    stars: Array<u32>,
    version: u32,
}

fn fixture() -> AttackFixture {
    FileParser::<AttackFixture>::parse_json(@FileTrait::new("fixtures/attack.json")).unwrap()
}

#[test]
fn test_parity_decks_and_stars() {
    let fixture = fixture();
    assert_eq!(fixture.version, 1);
    assert_eq!(fixture.origin, ORIGIN.into());
    assert_eq!(fixture.deck_percent, deck_size(100));
    // Each deck: `[seed, slots, n, plans x n, size, deck x size]`, the word `Poseidon(seed)`
    let values = fixture.decks.span();
    let mut at: u32 = 0;
    let mut cases: u32 = 0;
    while at < values.len() {
        let seed: felt252 = (*values.at(at)).into();
        let slots: u8 = (*values.at(at + 1)).try_into().unwrap();
        let n = *values.at(at + 2);
        let mut plans: Array<u8> = array![];
        let mut i: u32 = 0;
        while i != n {
            plans.append((*values.at(at + 3 + i)).try_into().unwrap());
            i += 1;
        }
        let size = *values.at(at + 3 + n);
        let out = deck(plans.span(), slots, poseidon_hash_span(array![seed].span()));
        assert_eq!(out.len(), size);
        let mut k: u32 = 0;
        while k != size {
            assert_eq!((*out.at(k)).into(), *values.at(at + 4 + n + k));
            k += 1;
        }
        at += 4 + n + size;
        cases += 1;
    }
    assert_eq!(cases, 21);
    // Each star case: `[score, target, stars]`
    let values = fixture.stars.span();
    let mut at: u32 = 0;
    while at < values.len() {
        let expected: u8 = (*values.at(at + 2)).try_into().unwrap();
        assert_eq!(stars(*values.at(at), *values.at(at + 1)), expected);
        at += 3;
    }
}

/// Each attack of the fixture played on `Arena` (its deck and target forced on an attack started
/// on Bob): `[target, size, deck x size, (discard, orientation, x, y, score) x size, stars]`, the
/// running score after each move and the stars at the end, as game-core's.
#[test]
fn test_parity_attacks_played_on_arena() {
    let fixture = fixture();
    let values = fixture.attacks.span();
    let mut at: u32 = 0;
    let mut cases: u32 = 0;
    while at < values.len() {
        let target = *values.at(at);
        let size = *values.at(at + 1);
        let mut plans: Array<u8> = array![];
        let mut i: u32 = 0;
        while i != size {
            plans.append((*values.at(at + 2 + i)).try_into().unwrap());
            i += 1;
        }
        let world = duel(1000);
        search(world, ALICE(), 'S1');
        start_on(world, BOB(), 'A0');
        force(world, plans.span(), target);
        let mut last: u8 = 0;
        let mut m: u32 = 0;
        while m != size {
            let base = at + 2 + size + 5 * m;
            start_cheat_caller_address(world.arena.contract_address, ALICE());
            let x: u8 = (*values.at(base + 2)).try_into().unwrap();
            let y: u8 = (*values.at(base + 3)).try_into().unwrap();
            last =
                if *values.at(base) == 1 {
                    world.arena.play(true, 0, 0, 0)
                } else {
                    world
                        .arena
                        .play(
                            false,
                            (*values.at(base + 1)).try_into().unwrap(),
                            absolute(x),
                            absolute(y),
                        )
                };
            stop_cheat_caller_address(world.arena.contract_address);
            assert_eq!(world.arena.attack(ALICE()).score, *values.at(base + 4));
            m += 1;
        }
        let expected: u8 = (*values.at(at + 2 + 6 * size)).try_into().unwrap();
        assert_eq!(last, expected);
        assert_eq!(world.arena.attack(ALICE()).status, STATUS_FINISHED);
        at += 3 + 6 * size;
        cases += 1;
    }
    assert_eq!(cases, 6);
}

// The start

#[test]
fn test_arena_start_snapshots_the_village() {
    let world = duel(1000);
    search(world, ALICE(), 'S1');
    let layout = world.village.active_layout(BOB().into());
    assert(layout.score != 0, 'Bob scores nothing');
    let mut spy = spy_events();
    assert_eq!(start_on(world, BOB(), 'A0'), 1);
    let attack = world.arena.attack(ALICE());
    assert_eq!(attack.id, 1);
    assert_eq!(attack.status, STATUS_OPEN);
    assert_eq!(attack.defender, BOB());
    assert!(!attack.npc);
    assert_eq!(attack.target, layout.score);
    assert_eq!((attack.size, attack.played, attack.score), (11, 0, 0));
    assert_eq!(attack.started_at, START + INITIAL_SHIELD);
    assert(attack.game != 0, 'no game');
    // The deck: Bob's two stops and 9 extras, ordered by the start's VRF word
    let expected = deck(array![17, 17].span(), 9, attack_random(world.arena.contract_address, 1));
    let queue = world.arena.queue(ALICE());
    assert_eq!(queue, array![*expected.at(0), *expected.at(1), *expected.at(2)]);
    let arena = world.arena.contract_address;
    spy
        .assert_emitted(
            @array![
                (
                    arena,
                    ArenaEvent::AttacksEvent(
                        AttacksEvent::AttackOpened(
                            AttackOpened {
                                attacker: ALICE(),
                                defender: BOB(),
                                id: 1,
                                npc: false,
                                offer: offer_of(1000, 1000),
                                target: layout.score,
                                tiles: 11,
                            },
                        ),
                    ),
                ),
                (
                    arena,
                    ArenaEvent::DeckableEvent(
                        DeckEvent::TileDrawn(
                            TileDrawn { attacker: ALICE(), id: 1, draw: 2, plan: *expected.at(2) },
                        ),
                    ),
                ),
            ],
        );
}

#[test]
fn test_arena_start_shields_the_defender_and_holds_the_cost() {
    let world = started();
    let shields = IShieldableDispatcher { contract_address: world.matchmaker.contract_address };
    assert!(shields.shield(BOB()).up);
    let cost: u32 = cost_of(1000, 1000).into();
    assert_eq!(world.crowns.crowns(ALICE()), 1000 - cost);
    assert_eq!(world.crowns.held(ALICE()), cost);
    assert_eq!(world.crowns.crowns(BOB()), 1000);
}

#[test]
#[feature("safe_dispatcher")]
fn test_arena_start_without_a_draw_or_on_another_fails() {
    let world = duel(1000);
    tx('A0');
    start_cheat_caller_address(world.arena.contract_address, ALICE());
    match safe(world).start(BOB()) {
        Result::Ok(_) => panic!("started with nothing drawn"),
        Result::Err(data) => assert_eq!(*data.at(0), 'Matchmaker: nothing drawn'),
    }
    stop_cheat_caller_address(world.arena.contract_address);
    search(world, ALICE(), 'S1');
    tx('A1');
    start_cheat_caller_address(world.arena.contract_address, ALICE());
    match safe(world).start(CAROL()) {
        Result::Ok(_) => panic!("started on another"),
        Result::Err(data) => assert_eq!(*data.at(0), 'Matchmaker: not the drawn'),
    }
}

/// An opponent that cannot be attacked is skipped, not a trap: the start does not revert, the
/// match is cancelled (the next `search` is free, no "Next" to pay), nothing moves, no shield.
fn assert_skipped(world: World, defender: ContractAddress, crowns: u32) {
    let mut spy = spy_events();
    assert_eq!(start_on(world, defender, 'A0'), 1);
    let attack = world.arena.attack(ALICE());
    assert_eq!((attack.id, attack.status, attack.defender), (1, STATUS_SKIPPED, defender));
    assert(world.matchmaker.current_match(ALICE()).opponent.is_zero(), 'match not cancelled');
    assert_eq!(world.crowns.crowns(ALICE()), crowns);
    assert_eq!(world.crowns.held(ALICE()), 0);
    assert_eq!(world.arena.queue(ALICE()), array![]);
    spy
        .assert_emitted(
            @array![
                (
                    world.arena.contract_address,
                    ArenaEvent::AttacksEvent(
                        AttacksEvent::AttackSkipped(
                            AttackSkipped { attacker: ALICE(), defender, id: 1 },
                        ),
                    ),
                ),
            ],
        );
    // The next search is free, and the next start has the next number
    assert(search(world, ALICE(), 'S2') == defender, 'not drawn again');
    assert_eq!(start_on(world, defender, 'A1'), 2);
    assert_eq!(world.arena.attack(ALICE()).status, STATUS_SKIPPED);
}

#[test]
fn test_arena_start_on_a_village_with_no_layout_skips_it() {
    let world = world();
    join(world, ALICE());
    join(world, BOB());
    start_cheat_block_timestamp_global(START + INITIAL_SHIELD);
    world.matchmaker.release_shields(2);
    search(world, ALICE(), 'S1');
    assert_skipped(world, BOB(), 0);
    let shields = IShieldableDispatcher { contract_address: world.matchmaker.contract_address };
    assert!(!shields.shield(BOB()).up);
}

/// The Town Hall alone is a village: its deck is all extras, its target 0 (any score earns 3).
#[test]
fn test_arena_start_on_the_town_hall_alone_plays_extras() {
    let world = duel(1000);
    save(world, BOB(), array![]);
    search(world, ALICE(), 'S1');
    start_on(world, BOB(), 'A0');
    let attack = world.arena.attack(ALICE());
    assert_eq!((attack.status, attack.size, attack.target), (STATUS_OPEN, 11, 0));
    let expected = deck(array![].span(), 9, attack_random(world.arena.contract_address, 1));
    assert_eq!(
        world.arena.queue(ALICE()), array![*expected.at(0), *expected.at(1), *expected.at(2)],
    );
}

// The moves and the end

#[test]
fn test_arena_attack_finishes_and_settles() {
    let world = started();
    let attack = world.arena.attack(ALICE());
    let target = attack.target;
    let mut spy = spy_events();
    assert_eq!(play(world, 1, 1, -1), 0);
    let first = world.arena.attack(ALICE());
    assert_eq!((first.status, first.played), (STATUS_OPEN, 1));
    assert!(first.score != 0 && first.score < target);
    assert_eq!(world.arena.queue(ALICE()), array![17]);
    // The last move ends: the village's tiles round the same Town Hall score its score, 3 stars
    let stars = play(world, 1, -1, 1);
    let end = world.arena.attack(ALICE());
    assert_eq!((end.status, end.played, end.score, end.stars), (STATUS_FINISHED, 2, target, 3));
    assert_eq!(stars, 3);
    assert_eq!(world.arena.queue(ALICE()), array![]);
    // The crowns: the hold back, then 3 stars of the offer taken from Bob
    let prize = prize_of(offer_of(1000, 1000), 3);
    assert_eq!(world.crowns.crowns(ALICE()), 1000 + prize);
    assert_eq!(world.crowns.crowns(BOB()), 1000 - prize);
    assert_eq!(world.crowns.held(ALICE()), 0);
    // The spoils in `Account` (20 XP, an epic chest) and the missions in `Missions`
    assert_eq!(IAccountDispatcher { contract_address: world.account }.purse(ALICE().into()).xp, 20);
    let day = (START + INITIAL_SHIELD) / DAY;
    assert_eq!(
        IMissionsLeagueDispatcher { contract_address: world.missions }
            .pvp_progress(ALICE().into(), DAILY, day),
        PvpProgress { attacks: 1, stars: 3, wins: 1, three_stars: 1, claimed: 0 },
    );
    let arena = world.arena.contract_address;
    spy
        .assert_emitted(
            @array![
                (
                    arena,
                    ArenaEvent::AttacksEvent(
                        AttacksEvent::AttackPlayed(
                            AttackPlayed {
                                attacker: ALICE(),
                                id: 1,
                                index: 0,
                                plan: 17,
                                discard: false,
                                orientation: 1,
                                x: at(1),
                                y: at(-1),
                                score: first.score,
                            },
                        ),
                    ),
                ),
                (
                    arena,
                    ArenaEvent::AttacksEvent(
                        AttacksEvent::AttackFinished(
                            AttackFinished {
                                attacker: ALICE(),
                                defender: BOB(),
                                id: 1,
                                game_id: attack.game,
                                score: target,
                                stars: 3,
                                surrendered: false,
                                gained: prize,
                                lost: 0,
                            },
                        ),
                    ),
                ),
            ],
        );
}

#[test]
fn test_arena_discards_score_nothing_and_lose_the_cost() {
    let world = started();
    discard(world);
    assert_eq!(discard(world), 0);
    let attack = world.arena.attack(ALICE());
    assert_eq!((attack.status, attack.score, attack.stars), (STATUS_FINISHED, 0, 0));
    let cost: u32 = cost_of(1000, 1000).into();
    assert_eq!(world.crowns.crowns(ALICE()), 1000 - cost);
    assert_eq!(world.crowns.crowns(BOB()), 1000 + cost);
    // No spoils at 0 stars; the attack counts for the missions
    assert_eq!(IAccountDispatcher { contract_address: world.account }.purse(ALICE().into()).xp, 0);
    let day = (START + INITIAL_SHIELD) / DAY;
    assert_eq!(
        IMissionsLeagueDispatcher { contract_address: world.missions }
            .pvp_progress(ALICE().into(), DAILY, day)
            .attacks,
        1,
    );
}

/// The board is unbounded round the Town Hall: a tile far from it is played where it fits.
#[test]
fn test_arena_board_has_no_territory() {
    let world = started();
    force(world, array![10, 10, 10, 10, 10].span(), 1000);
    // The road west of the Town Hall's north-west cell, carried west four tiles
    play(world, 1, -1, 1);
    play(world, 1, -2, 1);
    play(world, 1, -3, 1);
    play(world, 1, -4, 1);
    assert_eq!(world.arena.attack(ALICE()).played, 4);
}

#[test]
#[feature("safe_dispatcher")]
fn test_arena_move_that_does_not_fit_fails() {
    let world = started();
    start_cheat_caller_address(world.arena.contract_address, ALICE());
    // South of the Town Hall's south-west cell: its city faces a road
    match safe(world).play(false, 1, at(0), at(-1)) {
        Result::Ok(_) => panic!("played a misfit"),
        Result::Err(data) => assert_eq!(*data.at(0), 'Tile: cannot place'),
    }
    match safe(world).play(false, 1, at(1), at(1)) {
        Result::Ok(_) => panic!("played on the Town Hall"),
        Result::Err(data) => assert_eq!(*data.at(0), 'Tile: already exists'),
    }
    match safe(world).play(false, 1, at(3), at(3)) {
        Result::Ok(_) => panic!("played with no neighbour"),
        Result::Err(data) => assert_eq!(*data.at(0), 'Tile: no neighbors'),
    }
    match safe(world).play(false, 5, at(1), at(-1)) {
        Result::Ok(_) => panic!("played a bad orientation"),
        Result::Err(data) => assert_eq!(*data.at(0), 'Engine: invalid orientation'),
    }
    match safe(world).play(false, 1, 0, at(-1)) {
        Result::Ok(_) => panic!("played off the board"),
        Result::Err(data) => assert_eq!(*data.at(0), 'Engine: invalid position'),
    }
    assert_eq!(world.arena.attack(ALICE()).played, 0);
}

/// The snapshot: what the defender does during the attack changes nothing of it.
#[test]
fn test_arena_snapshot_holds_when_the_village_changes() {
    let world = duel(1000);
    search(world, ALICE(), 'S1');
    start_on(world, BOB(), 'A0');
    let before = world.arena.attack(ALICE());
    let queue = world.arena.queue(ALICE());
    save(world, BOB(), array![cell(17, 1, 1, -1), cell(17, 1, -1, 1), cell(17, 1, 1, -2)]);
    assert!(world.village.active_layout(BOB().into()).score != before.target);
    assert_eq!(world.arena.attack(ALICE()), before);
    assert_eq!(world.arena.queue(ALICE()), queue);
}

#[test]
fn test_arena_surrender_is_a_defeat_its_score_kept() {
    let world = started();
    play(world, 1, 1, -1);
    let score = world.arena.attack(ALICE()).score;
    let mut spy = spy_events();
    surrender(world);
    let attack = world.arena.attack(ALICE());
    assert_eq!((attack.status, attack.stars, attack.score), (STATUS_SURRENDERED, 0, score));
    let cost: u32 = cost_of(1000, 1000).into();
    assert_eq!(world.crowns.crowns(ALICE()), 1000 - cost);
    assert_eq!(world.crowns.crowns(BOB()), 1000 + cost);
    assert_eq!(world.crowns.held(ALICE()), 0);
    spy
        .assert_emitted(
            @array![
                (
                    world.arena.contract_address,
                    ArenaEvent::AttacksEvent(
                        AttacksEvent::AttackFinished(
                            AttackFinished {
                                attacker: ALICE(),
                                defender: BOB(),
                                id: 1,
                                game_id: attack.game,
                                score,
                                stars: 0,
                                surrendered: true,
                                gained: 0,
                                lost: cost,
                            },
                        ),
                    ),
                ),
            ],
        );
}

/// An attack left open keeps the hold and blocks its attacker: no other start, no other draw.
#[test]
#[feature("safe_dispatcher")]
fn test_arena_second_attack_while_one_is_open_fails() {
    let world = started();
    tx('A9');
    start_cheat_caller_address(world.arena.contract_address, ALICE());
    match safe(world).start(BOB()) {
        Result::Ok(_) => panic!("two attacks open"),
        Result::Err(data) => assert_eq!(*data.at(0), 'Arena: attack open'),
    }
    stop_cheat_caller_address(world.arena.contract_address);
    tx('S2');
    start_cheat_caller_address(world.matchmaker.contract_address, ALICE());
    let matchmaker = IMatchmakerSafeDispatcher {
        contract_address: world.matchmaker.contract_address,
    };
    match matchmaker.search() {
        Result::Ok(_) => panic!("drew during an attack"),
        Result::Err(data) => assert_eq!(*data.at(0), 'Matchmaker: attack started'),
    }
}

#[test]
#[feature("safe_dispatcher")]
fn test_arena_move_after_the_end_or_a_surrender_fails() {
    let world = started();
    play(world, 1, 1, -1);
    play(world, 1, -1, 1);
    start_cheat_caller_address(world.arena.contract_address, ALICE());
    match safe(world).play(true, 0, 0, 0) {
        Result::Ok(_) => panic!("played after the end"),
        Result::Err(data) => assert_eq!(*data.at(0), 'Arena: no attack'),
    }
    match safe(world).surrender() {
        Result::Ok(_) => panic!("surrendered after the end"),
        Result::Err(data) => assert_eq!(*data.at(0), 'Arena: no attack'),
    }
    let world = started();
    surrender(world);
    start_cheat_caller_address(world.arena.contract_address, ALICE());
    match safe(world).play(false, 1, at(1), at(-1)) {
        Result::Ok(_) => panic!("played after a surrender"),
        Result::Err(data) => assert_eq!(*data.at(0), 'Arena: no attack'),
    }
}

#[test]
#[feature("safe_dispatcher")]
fn test_arena_no_move_without_an_attack() {
    let world = duel(1000);
    start_cheat_caller_address(world.arena.contract_address, ALICE());
    match safe(world).play(true, 0, 0, 0) {
        Result::Ok(_) => panic!("played with no attack"),
        Result::Err(data) => assert_eq!(*data.at(0), 'Arena: no attack'),
    }
}

/// After an attack, the next one has the next number, a deck and a game of its own.
#[test]
fn test_arena_attacks_are_numbered() {
    let world = started();
    let first = world.arena.attack(ALICE());
    play(world, 1, 1, -1);
    play(world, 1, -1, 1);
    // Bob is shielded: Alice draws again once his shield is down
    start_cheat_block_timestamp_global(START + INITIAL_SHIELD + 9 * 3600);
    world.matchmaker.release_shields(2);
    search(world, ALICE(), 'S2');
    assert_eq!(start_on(world, BOB(), 'B0'), 2);
    let second = world.arena.attack(ALICE());
    assert_eq!((second.id, second.status, second.played), (2, STATUS_OPEN, 0));
    assert!(second.game != first.game);
}

// NPC villages (Story levels)

/// Alice alone in the pool with NPC 1, mapped to level 1 of campaign 1: two stops after its
/// starter (a straight road at the centre), target `target`.
fn npc_duel(target: u32) -> World {
    let world = world();
    join(world, ALICE());
    start_cheat_block_timestamp_global(START + INITIAL_SHIELD);
    world.matchmaker.release_shields(1);
    start_cheat_caller_address(world.matchmaker.contract_address, OWNER());
    IMatchmakerAdminDispatcher { contract_address: world.matchmaker.contract_address }
        .set_npc(1, 0);
    stop_cheat_caller_address(world.matchmaker.contract_address);
    start_cheat_caller_address(world.story.contract_address, OWNER());
    world.story.set_campaign(1, 1, 0);
    let starter = StoryTile { plan: 9, orientation: 3, x: CENTER, y: CENTER };
    world.story.set_level(1, 1, array![17, 17].span(), starter, array![].span(), target);
    stop_cheat_caller_address(world.story.contract_address);
    world
}

fn map_npc(world: World) {
    start_cheat_caller_address(world.arena.contract_address, OWNER());
    world.admin.set_npc_level(1, 1, 1);
    stop_cheat_caller_address(world.arena.contract_address);
}

/// An NPC is attacked on its Story level: its plans shuffled with no extras (game-core's
/// `attackDeck(plans, 0, random)`), its starter on the board, its target the level's.
#[test]
fn test_arena_npc_attack_on_its_story_level() {
    let world = npc_duel(1);
    map_npc(world);
    assert(search(world, ALICE(), 'S1') == NPC_1(), 'NPC not drawn');
    start_on(world, NPC_1(), 'A0');
    let attack = world.arena.attack(ALICE());
    assert!(attack.npc);
    assert_eq!((attack.target, attack.size), (1, 2));
    assert_eq!(world.arena.queue(ALICE()), array![17, 17]);
    // The level's board: a stop on each side of its starter's road
    play(world, 1, 1, 0);
    assert_eq!(play(world, 1, -1, 0), 3);
    // A win against an NPC mints the attacker's prize; the NPC's crowns stay; no spoils, no
    // missions (`MISSIONS_COUNT_NPC`)
    assert_eq!(world.crowns.crowns(ALICE()), prize_of(offer_of(0, 0), 3));
    assert_eq!(world.crowns.crowns(NPC_1()), 0);
    assert_eq!(IAccountDispatcher { contract_address: world.account }.purse(ALICE().into()).xp, 0);
}

#[test]
fn test_arena_npc_without_a_level_is_skipped() {
    let world = npc_duel(1);
    search(world, ALICE(), 'S1');
    assert_skipped(world, NPC_1(), 0);
}

#[test]
#[feature("safe_dispatcher")]
fn test_arena_admin_is_the_owner() {
    let world = world();
    let admin = IArenaAdminSafeDispatcher { contract_address: world.arena.contract_address };
    start_cheat_caller_address(world.arena.contract_address, ANYONE());
    match admin.set_npc_level(1, 1, 1) {
        Result::Ok(_) => panic!("a stranger mapped an NPC"),
        Result::Err(data) => assert_eq!(*data.at(0), 'Ownable: caller is not owner'),
    }
    match admin.set_wiring(ANYONE(), ANYONE(), ANYONE()) {
        Result::Ok(_) => panic!("a stranger rewired"),
        Result::Err(data) => assert_eq!(*data.at(0), 'Ownable: caller is not owner'),
    }
    start_cheat_caller_address(world.arena.contract_address, OWNER());
    match admin.set_npc_level(0, 1, 1) {
        Result::Ok(_) => panic!("mapped NPC 0"),
        Result::Err(data) => assert_eq!(*data.at(0), 'Arena: invalid npc'),
    }
    match admin.set_wiring(ANYONE(), Zero::zero(), ANYONE()) {
        Result::Ok(_) => panic!("wired zero"),
        Result::Err(data) => assert_eq!(*data.at(0), 'Arena: address is zero'),
    }
    world.admin.set_npc_level(7, 2, 3);
    assert_eq!(world.arena.npc_level(7), NpcLevel { campaign: 2, level: 3 });
    world.admin.set_npc_level(7, 0, 3);
    assert_eq!(world.arena.npc_level(7), NpcLevel { campaign: 0, level: 0 });
}

// The calls counted (#1190's acceptance): each mocked once at an address with no contract, so a
// second call, or a call to anything else there, fails

fn MATCHMAKER_X() -> ContractAddress {
    'MATCHMAKER_X'.try_into().unwrap()
}

fn VILLAGE_X() -> ContractAddress {
    'VILLAGE_X'.try_into().unwrap()
}

fn STORY_X() -> ContractAddress {
    'STORY_X'.try_into().unwrap()
}

fn MISSIONS_X() -> ContractAddress {
    'MISSIONS_X'.try_into().unwrap()
}

fn ACCOUNT_X() -> ContractAddress {
    'ACCOUNT_X'.try_into().unwrap()
}

/// `start` makes 2 calls (the snapshot, `start_attack`; the VRF's apart), each `play` 0, and the
/// end 1 (`settle`).
#[test]
fn test_arena_calls_start_2_play_0_end_1() {
    start_cheat_block_timestamp_global(START);
    let provider = deploy("MockVrfProvider", array![]);
    let address = deploy(
        "Arena",
        array![
            OWNER().into(), MATCHMAKER_X().into(), VILLAGE_X().into(), STORY_X().into(),
            provider.into(), engine_class(),
        ],
    );
    let arena = IArenaDispatcher { contract_address: address };
    let layout = Layout {
        slot: 0, tiles: 2, slots: 9, score: 100, packed: encode(two_stops().span()).span(),
    };
    mock_call(VILLAGE_X(), selector!("active_layout"), layout, 1);
    let matched = Match { opponent: BOB(), offer: 10, cost: 5, started: true };
    mock_call(MATCHMAKER_X(), selector!("start_attack"), matched, 1);
    tx('A0');
    start_cheat_caller_address(address, ALICE());
    assert_eq!(arena.start(BOB()), 1);
    let size = arena.attack(ALICE()).size;
    assert_eq!(size, 11);
    let mut i: u8 = 1;
    while i != size {
        assert_eq!(arena.play(true, 0, 0, 0), 0);
        i += 1;
    }
    let settled = Settlement { attacker: 5, defender: 10, gained: 0, lost: 5 };
    mock_call(MATCHMAKER_X(), selector!("settle"), settled, 1);
    assert_eq!(arena.play(true, 0, 0, 0), 0);
    assert_eq!(arena.attack(ALICE()).status, STATUS_FINISHED);
    // An NPC: the Story level's view, then `start_attack`
    let address = deploy(
        "Arena",
        array![
            OWNER().into(), MATCHMAKER_X().into(), VILLAGE_X().into(), STORY_X().into(),
            provider.into(), engine_class(),
        ],
    );
    let arena = IArenaDispatcher { contract_address: address };
    start_cheat_caller_address(address, OWNER());
    IArenaAdminDispatcher { contract_address: address }.set_npc_level(1, 1, 1);
    let level = paved::systems::story::StoryLevel {
        plans: array![17, 17],
        starter: StoryTile { plan: 9, orientation: 3, x: CENTER, y: CENTER },
        placed: array![],
        target: 1,
    };
    mock_call(STORY_X(), selector!("level"), level, 1);
    let matched = Match { opponent: NPC_1(), offer: 10, cost: 5, started: true };
    mock_call(MATCHMAKER_X(), selector!("start_attack"), matched, 1);
    tx('A1');
    start_cheat_caller_address(address, ALICE());
    assert_eq!(arena.start(NPC_1()), 1);
    assert_eq!(arena.attack(ALICE()).size, 2);
}

/// The end makes 2 calls from `Matchmaker` on a win (`Account.grant`, `Missions.report_outcome`),
/// 1 at 0 stars (no spoils).
#[test]
fn test_matchmaker_end_calls_2() {
    start_cheat_block_timestamp_global(START);
    let provider = deploy("MockVrfProvider", array![]);
    let address = deploy(
        "Matchmaker",
        array![OWNER().into(), MISSIONS_X().into(), ACCOUNT_X().into(), provider.into()],
    );
    let matchmaker = IMatchmakerDispatcher { contract_address: address };
    start_cheat_caller_address(address, OWNER());
    IMatchmakerAdminDispatcher { contract_address: address }.set_operator(OPERATOR(), true);
    start_cheat_caller_address(address, OPERATOR());
    matchmaker.join(ALICE());
    matchmaker.join(BOB());
    matchmaker.join(CAROL());
    start_cheat_block_timestamp_global(START + INITIAL_SHIELD);
    matchmaker.release_shields(3);
    // A win: the spoils and the report, once each
    tx('S1');
    start_cheat_caller_address(address, ALICE());
    let defender = matchmaker.search();
    start_cheat_caller_address(address, OPERATOR());
    matchmaker.start_attack(ALICE(), defender, true);
    mock_call(ACCOUNT_X(), selector!("grant"), 20_u64, 1);
    mock_call(MISSIONS_X(), selector!("report_outcome"), (), 1);
    matchmaker.settle(ALICE(), 3);
    // A defeat: the report alone
    tx('S2');
    start_cheat_caller_address(address, CAROL());
    let defender = matchmaker.search();
    start_cheat_caller_address(address, OPERATOR());
    matchmaker.start_attack(CAROL(), defender, true);
    mock_call(MISSIONS_X(), selector!("report_outcome"), (), 1);
    matchmaker.settle(CAROL(), 0);
}

/// Season 1 starts at the March equinox of 2027 (`matchmaker_system`'s `SEASON_START`).
const SEASON_START: u64 = 1805574281;

/// A `Matchmaker` calling `Account` and `Missions` at addresses with no contract, its season clock
/// set; Alice and Bob joined and given `alice` and `bob` crowns in season 1 (no season to close),
/// their shields released, and Alice's attack on Bob started.
fn league_matchmaker(alice: u32, bob: u32) -> IMatchmakerDispatcher {
    start_cheat_block_timestamp_global(START);
    let provider = deploy("MockVrfProvider", array![]);
    let address = deploy(
        "Matchmaker",
        array![OWNER().into(), MISSIONS_X().into(), ACCOUNT_X().into(), provider.into()],
    );
    let matchmaker = IMatchmakerDispatcher { contract_address: address };
    start_cheat_caller_address(address, OWNER());
    let admin = IMatchmakerAdminDispatcher { contract_address: address };
    admin.set_operator(OPERATOR(), true);
    admin.set_season_clock(SEASON_START);
    start_cheat_block_timestamp_global(SEASON_START);
    start_cheat_caller_address(address, OPERATOR());
    matchmaker.join(ALICE());
    matchmaker.join(BOB());
    matchmaker.set_crowns(ALICE(), alice);
    matchmaker.set_crowns(BOB(), bob);
    start_cheat_block_timestamp_global(SEASON_START + INITIAL_SHIELD);
    matchmaker.release_shields(2);
    tx('S1');
    start_cheat_caller_address(address, ALICE());
    assert(matchmaker.search() == BOB(), 'not bob');
    start_cheat_caller_address(address, OPERATOR());
    matchmaker.start_attack(ALICE(), BOB(), true);
    matchmaker
}

/// A league group reached in a settlement rides on the `Herald`'s one call: a win that enters a
/// group still makes 2 calls from `Matchmaker`, a defence that enters one makes 1 (#1190's review).
#[test]
fn test_matchmaker_end_calls_2_when_a_league_group_is_reached() {
    // Alice 390 (Unranked) wins 3 stars on Bob 420: 422, Bronze III, her first group
    let matchmaker = league_matchmaker(390, 420);
    mock_call(ACCOUNT_X(), selector!("grant"), 20_u64, 1);
    mock_call(MISSIONS_X(), selector!("report_outcome"), (), 1);
    let outcome = matchmaker.settle(ALICE(), 3);
    assert_eq!(outcome.attacker, 422);
    // Bob 390 defends against Alice 400: Alice's 0-star cost goes to Bob, 410, his first group
    let matchmaker = league_matchmaker(400, 390);
    mock_call(MISSIONS_X(), selector!("report_outcome"), (), 1);
    let outcome = matchmaker.settle(ALICE(), 0);
    assert!(outcome.defender >= 400);
}

/// `Missions` counts the groups the `Herald`'s report carries, the player's and its rival's, and
/// no task of an uncounted game.
#[test]
fn test_herald_reports_the_league_groups() {
    let world = world();
    let report = Outcome {
        mode: MODE_ATTACK, tally: 0, stars: 3, flags: FLAG_UNCOUNTED, league: 1, rival_league: 4,
    };
    start_cheat_caller_address(world.missions, world.matchmaker.contract_address);
    IHeraldDispatcher { contract_address: world.missions }
        .report_outcome(ALICE().into(), report.pack(), BOB().into());
    let league = IMissionsLeagueDispatcher { contract_address: world.missions };
    assert_eq!(league.league_groups(ALICE().into()), 1);
    assert_eq!(league.league_groups(BOB().into()), 2);
    assert_eq!(league.pvp_progress(ALICE().into(), DAILY, START / DAY), Default::default());
}

// Storage pinned by name (`docs/architecture/upgrades.md`)

fn raw(address: ContractAddress, name: felt252) -> felt252 {
    *load(address, name, 1).at(0)
}

fn raw_entry(address: ContractAddress, name: felt252, keys: Array<felt252>) -> felt252 {
    *load(address, map_entry_address(name, keys.span()), 1).at(0)
}

#[test]
fn test_arena_storage_is_pinned_by_name() {
    let world = started();
    play(world, 1, 1, -1);
    let address = world.arena.contract_address;
    let alice: felt252 = ALICE().into();
    let attack = world.arena.attack(ALICE());
    assert(raw(address, selector!("owner")) == OWNER().into(), 'Pin: owner');
    assert(
        raw(address, selector!("matchmaker")) == world.matchmaker.contract_address.into(),
        'Pin: matchmaker',
    );
    assert(
        raw(address, selector!("village")) == world.village.contract_address.into(), 'Pin: village',
    );
    assert(raw(address, selector!("story")) == world.story.contract_address.into(), 'Pin: story');
    assert(raw(address, selector!("vrf_provider")) == world.provider.into(), 'Pin: vrf_provider');
    assert(raw(address, selector!("engine_class")) == engine_class(), 'Pin: engine_class');
    assert(
        raw_entry(address, selector!("attack_slots"), array![alice]) == pack(attack),
        'Pin: attack_slots',
    );
    let word: u256 = raw_entry(address, selector!("attack_slots"), array![alice]).into();
    assert(word.low & 0xffffffffff == 1 + 0x100000000, 'Pin: attack_slots id, status');
    assert(
        raw_entry(address, selector!("attack_defenders"), array![alice]) == BOB().into(),
        'Pin: attack_defenders',
    );
    assert(
        raw_entry(address, selector!("deck_plans"), array![alice, 1, 0]) == 17 + 17 * 0x100,
        'Pin: deck_plans',
    );
    // The hold, in `Matchmaker`'s `CrownableComponent`
    let cost: felt252 = cost_of(1000, 1000).into();
    assert(
        raw_entry(
            world.matchmaker.contract_address, selector!("crown_holds"), array![alice],
        ) == cost,
        'Pin: crown_holds',
    );
    start_cheat_caller_address(address, OWNER());
    world.admin.set_npc_level(3, 1, 2);
    assert(
        raw_entry(address, selector!("npc_levels"), array![3]) == 1 + 2 * 0x100, 'Pin: npc_levels',
    );
}
