//! The player's loop on the whole set (#1200, D1), deployed and wired from the table
//! (`deploy_set`): found a village, save and activate a layout, attack, open and claim the chest,
//! claim a milestone, play the Puzzle and claim its day, buy a tile, upgrade the Town Hall, then a
//! week of every weekly event with the clock moved (register, play, claim): the Tournament, the
//! Joust, the Expedition, the Masterpiece and the Colossus. Every transaction is an entry point
//! called as its player, in a transaction of its own.
//!
//! **The call budget.** After each transaction, the calls it made between the game's contracts are
//! counted in snforge's call trace (`calls`: contract calls, not the library calls to `Engine`; the
//! VRF provider and the tokens apart, as the plan counts them) and compared with the plan's budget
//! (`docs/architecture/contracts-v2.md`, section 5, "Calls"; the as-built figures in section 23).
//! A call added to a transaction fails this test.
//!
//! **Test shortcuts**, each named where it is made: what a test cannot reach in a few steps is
//! written in storage, as the feature's own tests do (an attack's deck, the XP of earlier play, an
//! event's bag, the Colossus's raised boards, a week's totals). **One stand-in**: no contract of
//! the set joins a founded village to `Matchmaker` (its `join` is an operator's, and the v1
//! `Village`
//! that called it is gone); the loop joins both players as an operator the test sets, outside the
//! table (the gap is #1330).

use core::num::traits::Zero;
use core::testing::get_available_gas;
use paved::attack::packing::pack as pack_attack;
use paved::components::guild::{IGuildDispatcher, IGuildDispatcherTrait};
use paved::components::joust::{IJoustDispatcher, IJoustDispatcherTrait};
use paved::constants::{CENTER, TASK_PVP_ATTACK, TASK_PVP_STARS, TASK_PVP_THREE_STARS, TASK_PVP_WIN};
use paved::estate::inventory::{copies, locate};
use paved::estate::rules::town_hall_price;
use paved::matchmaker::leagues::floor_of;
use paved::schedule::clock::{DAY_S, FIRST_MONDAY_S, KIND_EXPEDITION, KIND_MASTERPIECE, WEEK_S};
use paved::shop::rules::{offer_at, offers, price};
use paved::systems::account::{
    IAccountChestsDispatcher, IAccountChestsDispatcherTrait, IAccountDispatcher,
    IAccountDispatcherTrait, IAccountEstateDispatcher, IAccountEstateDispatcherTrait,
    IAccountShopDispatcher, IAccountShopDispatcherTrait, PursePacking,
};
use paved::systems::arena::{IArenaDispatcher, IArenaDispatcherTrait};
use paved::systems::colossus::{
    IColossusDispatcher, IColossusDispatcherTrait, IColossusSafeDispatcher,
    IColossusSafeDispatcherTrait,
};
use paved::systems::masterpiece::{IMasterpieceDispatcher, IMasterpieceDispatcherTrait};
use paved::systems::matchmaker::{
    IMatchmakerAdminDispatcher, IMatchmakerAdminDispatcherTrait, IMatchmakerDispatcher,
    IMatchmakerDispatcherTrait,
};
use paved::systems::missions::{
    IMissionsDispatcher, IMissionsDispatcherTrait, IMissionsMilestonesDispatcher,
    IMissionsMilestonesDispatcherTrait,
};
use paved::systems::tournament::{ITournamentDispatcher, ITournamentDispatcherTrait};
use paved::systems::trial::{
    IPuzzleDispatcher, IPuzzleDispatcherTrait, ITrialDispatcher, ITrialDispatcherTrait,
};
use paved::systems::village::{IVillageDispatcher, IVillageDispatcherTrait};
use paved::systems::voyage::{IVoyageDispatcher, IVoyageDispatcherTrait};
use paved::tests::setup::setup::{ANYONE, OWNER, PLAYER, next_tx};
use paved::trial::context::{Context, KIND_JOUST, KIND_PUZZLE, KIND_TOURNAMENT, pack};
use paved::village::packing::{LayoutTile, ORIGIN, encode};
use quiver_quest::types::schedule::QuestSchedule;
use quiver_quest::types::task::QuestTask;
use snforge_std::trace::{CallTrace, CallType, get_call_trace};
use snforge_std::{
    load, map_entry_address, start_cheat_block_timestamp_global, start_cheat_caller_address,
    stop_cheat_caller_address, store,
};
use starknet::ContractAddress;
use super::deploy::{Deployment, DeploymentTrait, deploy_set};
use super::wiring::{
    ACCOUNT, ARENA, CHALLENGE, COLOSSUS, ECONOMY, FAUCET, GUILD, MASTERPIECE, MATCHMAKER, MISSIONS,
    MOCK_ROUTER, PAVED_TOKEN, TOURNAMENT, TRIAL, VAULT, VILLAGE, VOYAGE, VRF_PROVIDER,
};

/// The week of the events; the loop starts on the Monday of the week before.
const WEEK: u32 = 3_000;

fn ALICE() -> ContractAddress {
    PLAYER()
}

fn BOB() -> ContractAddress {
    ANYONE()
}

/// Second `second` of day `day` (0: Monday) of week `week`.
fn on_day(week: u32, day: u64, second: u64) -> u64 {
    FIRST_MONDAY_S + week.into() * WEEK_S.into() + day * DAY_S + second
}

fn at_time(time: u64) {
    start_cheat_block_timestamp_global(time);
}

// The call budget

/// Whether `address` is one of the game's contracts (the VRF provider and the tokens apart).
fn is_game(d: @Deployment, address: ContractAddress) -> bool {
    let mut i: u8 = 0;
    let mut found = false;
    while i != VRF_PROVIDER {
        let apart = i == FAUCET || i == PAVED_TOKEN || i == MOCK_ROUTER || i == VAULT;
        if !apart && d.at(i) == address && address.is_non_zero() {
            found = true;
        }
        i += 1;
    }
    found
}

/// The contract calls between the game's contracts made under `trace`, at any depth.
fn calls(d: @Deployment, trace: @CallTrace) -> u32 {
    let mut n = 0;
    for call in trace.nested_calls.span() {
        let contract = match call.entry_point.call_type {
            CallType::Call => is_game(d, *call.entry_point.contract_address),
            CallType::Delegate => false,
        };
        if contract {
            n += 1;
        }
        n += calls(d, call);
    }
    n
}

/// Asserts that the last transaction (the test's last call to a contract) made `budget` calls
/// between the game's contracts, and prints them with its L2 gas since `start` (`as_`, `begin`:
/// the one call, as `tests/gas.cairo` measures it; the as-built table of contracts-v2.md, 23).
fn budget(d: @Deployment, budget: u32, label: ByteArray, start: u128) {
    let used = start - get_available_gas();
    let trace = get_call_trace();
    let last = trace.nested_calls.at(trace.nested_calls.len() - 1);
    let made = calls(d, last);
    println!("transaction: {}: {} calls (budget {}), {} gas", label, made, budget, used);
    assert!(made == budget, "call budget: {} made {} calls, its budget is {}", label, made, budget);
}

/// Runs what follows as `who` on `contract`, in a transaction of its own; the gas available then.
fn as_(contract: ContractAddress, who: ContractAddress) -> u128 {
    next_tx();
    start_cheat_caller_address(contract, who);
    get_available_gas()
}

/// A transaction of its own, its caller the test (a keeper's); the gas available then.
fn begin() -> u128 {
    next_tx();
    get_available_gas()
}

fn done(contract: ContractAddress) {
    stop_cheat_caller_address(contract);
}

fn cobbles(d: @Deployment, who: ContractAddress) -> u64 {
    IAccountDispatcher { contract_address: d.at(ACCOUNT) }.purse(who.into()).cobbles
}

// The test shortcuts (storage), each the feature's own tests' helper

/// Test shortcut: `who`'s XP set to `xp` (the XP of earlier play), the rest of its purse kept.
fn give_xp(d: @Deployment, who: ContractAddress, xp: u32) {
    let account = d.at(ACCOUNT);
    let mut purse = IAccountDispatcher { contract_address: account }.purse(who.into());
    purse.xp = xp;
    let slot = map_entry_address(selector!("accounts"), array![who.into()].span());
    store(account, slot, array![PursePacking::pack(purse)].span());
}

/// Test shortcut: 30 stops (plan 17) added to page 0 of `who`'s inventory (a chest's plans).
fn give_stops(d: @Deployment, who: ContractAddress) {
    let account = d.at(ACCOUNT);
    let slot = map_entry_address(selector!("stock"), array![who.into(), 0].span());
    let page = *load(account, slot, 1).at(0);
    store(account, slot, array![page + copies(30, locate(17).unwrap().1)].span());
}

/// Test shortcut (`tests::arena::force`): Alice's open attack's deck written as `plans`, its
/// target `target`, so its moves do not depend on the VRF word.
fn force_deck(d: @Deployment, plans: Span<u8>, target: u32) {
    let arena = d.at(ARENA);
    let alice: felt252 = ALICE().into();
    let mut attack = IArenaDispatcher { contract_address: arena }.attack(ALICE());
    let mut word: felt252 = 0;
    let mut unit: felt252 = 1;
    for plan in plans {
        word += (*plan).into() * unit;
        unit *= 0x100;
    }
    let key = array![alice, attack.id.into(), 0];
    store(arena, map_entry_address(selector!("deck_plans"), key.span()), array![word].span());
    attack.size = plans.len().try_into().unwrap();
    attack.target = target;
    let slot = map_entry_address(selector!("attack_slots"), array![alice].span());
    store(arena, slot, array![pack_attack(attack)].span());
}

/// Test shortcut (`gas::voyage_straights`, `gas::mp_cards`): a week's bag of only `RFFFRFFFR`
/// (code 10), written before its first draw.
fn straight_bag(contract: ContractAddress, name: felt252, key: Array<felt252>, count: u32) {
    let mut codes: Array<u8> = array![];
    let mut n: u32 = 0;
    while n != count {
        codes.append(10);
        n += 1;
    }
    let slot = map_entry_address(name, key.span());
    store(contract, slot, array![paved::ration::rules::pack(codes.span())].span());
}

/// A layout tile at `(x, y)` from the Town Hall's south-west cell.
fn cell(plan: u8, orientation: u8, x: i32, y: i32) -> LayoutTile {
    let origin: i32 = ORIGIN.into();
    LayoutTile {
        plan, orientation, x: (origin + x).try_into().unwrap(), y: (origin + y).try_into().unwrap(),
    }
}

fn from_center(d: i32) -> u32 {
    if d >= 0 {
        CENTER + d.try_into().unwrap()
    } else {
        CENTER - (-d).try_into().unwrap()
    }
}

// The loop

#[test]
fn test_assembly_player_loop_within_the_call_budget() {
    at_time(on_day(WEEK - 1, 0, 100));
    let d = deploy_set(true);
    play_loop(@d);
}

/// The loop on a deployment without the Challenge, PAVED and the Vault: it needs none of them.
#[test]
fn test_assembly_player_loop_without_the_economy() {
    at_time(on_day(WEEK - 1, 0, 100));
    let d = deploy_set(false);
    assert(d.at(CHALLENGE).is_zero() && d.at(ECONOMY).is_zero(), 'an economy contract');
    play_loop(@d);
}

fn play_loop(d: @Deployment) {
    let account = d.at(ACCOUNT);
    let village = d.at(VILLAGE);
    let matchmaker = d.at(MATCHMAKER);
    let arena = d.at(ARENA);
    let missions = d.at(MISSIONS);
    let trial = d.at(TRIAL);
    let estate = IAccountEstateDispatcher { contract_address: account };

    // 1. Found a village (Alice, and Bob her opponent)
    let gas = as_(account, ALICE());
    estate.found();
    budget(d, 0, "found", gas);
    done(account);
    as_(account, BOB());
    estate.found();
    done(account);

    // 2. Save a layout and activate it: Alice's Town Hall alone; Bob's two stops (the plans a
    // test shortcut gives him), each closing one of the Town Hall's roads
    let villages = IVillageDispatcher { contract_address: village };
    let gas = as_(village, ALICE());
    villages.save_layout(0, encode(array![].span()).span());
    budget(d, 1, "save a layout", gas);
    done(village);
    let gas = as_(village, ALICE());
    villages.activate_layout(0);
    budget(d, 0, "activate a layout", gas);
    done(village);
    give_stops(d, BOB());
    as_(village, BOB());
    villages.save_layout(0, encode(array![cell(17, 1, 1, -1), cell(17, 1, -1, 1)].span()).span());
    done(village);

    // 3. Attack. Stand-in: an operator joins both villages (no contract of the set does)
    let admin = IMatchmakerAdminDispatcher { contract_address: matchmaker };
    let pool = IMatchmakerDispatcher { contract_address: matchmaker };
    start_cheat_caller_address(matchmaker, OWNER());
    admin.set_operator(OWNER(), true);
    pool.join(ALICE());
    pool.join(BOB());
    done(matchmaker);
    // Thursday: the initial shields are down
    at_time(on_day(WEEK - 1, 3, 100));
    pool.release_shields(2);
    start_cheat_caller_address(matchmaker, OWNER());
    pool.set_crowns(ALICE(), 1000);
    pool.set_crowns(BOB(), 1000);
    done(matchmaker);
    // The day's quests the milestone counts (step 7), defined and listed by the owner
    define_pvp_dailies(d);
    as_(matchmaker, ALICE());
    assert(pool.search() == BOB(), 'Bob not drawn');
    done(matchmaker);
    let fight = IArenaDispatcher { contract_address: arena };
    let gas = as_(arena, ALICE());
    fight.start(BOB());
    budget(d, 2, "start an attack", gas);
    done(arena);
    let target = villages.active_layout(BOB().into()).score;
    force_deck(d, array![17, 17].span(), target);
    let gas = as_(arena, ALICE());
    fight.play(false, 1, from_center(1), from_center(-1));
    budget(d, 0, "an attack move", gas);
    done(arena);
    let gas = as_(arena, ALICE());
    let stars = fight.play(false, 1, from_center(-1), from_center(1));
    budget(d, 3, "end of an attack", gas);
    done(arena);
    assert(stars == 3, 'not three stars');
    let purse = IAccountDispatcher { contract_address: account }.purse(ALICE().into());
    assert(purse.xp == 20, 'no attack XP');

    // 4. Open the chest the attack granted, and claim a plan of it
    let chests = IAccountChestsDispatcher { contract_address: account };
    let gas = as_(account, ALICE());
    chests.open_chest();
    budget(d, 0, "open a chest", gas);
    done(account);
    let gas = as_(account, ALICE());
    chests.claim_chest(0);
    budget(d, 0, "claim a chest", gas);
    done(account);

    // 7. The day's milestone: the attack completed the four PvP dailies
    let day: u64 = on_day(WEEK - 1, 3, 0) / DAY_S;
    let before = cobbles(d, ALICE());
    let milestones = IMissionsMilestonesDispatcher { contract_address: missions };
    let gas = as_(missions, ALICE());
    milestones.claim_milestone(1, day, 0);
    budget(d, 1, "claim a milestone", gas);
    done(missions);
    assert(cobbles(d, ALICE()) == before + 10, 'no milestone Cobbles');

    // 8. The Puzzle: the day's game played and ended, its day claimed the next day
    let games = ITrialDispatcher { contract_address: trial };
    let puzzle = pack(Context { kind: KIND_PUZZLE, period: day.try_into().unwrap(), sub: 0 });
    let gas = as_(trial, ALICE());
    let game_id = games.start(puzzle);
    budget(d, 0, "start a Puzzle game", gas);
    done(trial);
    let gas = as_(trial, ALICE());
    games.surrender(game_id);
    budget(d, 0, "end a Puzzle game", gas);
    done(trial);
    at_time(on_day(WEEK - 1, 4, 100));
    let before = cobbles(d, ALICE());
    let gas = as_(trial, ALICE());
    IPuzzleDispatcher { contract_address: trial }.claim(array![day.try_into().unwrap()].span());
    budget(d, 1, "claim the Puzzle", gas);
    done(trial);
    assert(cobbles(d, ALICE()) == before + 250, 'no Puzzle Cobbles');

    // 5. Buy a tile of the day's shop (Friday), with the Puzzle's Cobbles
    let today: u32 = (on_day(WEEK - 1, 4, 0) / DAY_S).try_into().unwrap();
    let plan = offer_at(offers(today), 0);
    let gas = as_(account, ALICE());
    IAccountShopDispatcher { contract_address: account }.buy_tile(today, 0, price(plan));
    budget(d, 0, "buy a tile", gas);
    done(account);

    // 6. Upgrade the Town Hall. Test shortcut: the XP of earlier play (level 3)
    give_xp(d, ALICE(), 300);
    let gas = as_(account, ALICE());
    estate.upgrade_town_hall(town_hall_price(1));
    budget(d, 0, "upgrade the Town Hall", gas);
    done(account);

    // 9. The weekly events, from the Monday of WEEK
    at_time(on_day(WEEK, 0, 100));
    let tournament = d.at(TOURNAMENT);
    let guild = d.at(GUILD);
    let cup = ITournamentDispatcher { contract_address: tournament };
    let joust = IJoustDispatcher { contract_address: guild };
    // Both players in Gold (the same group), set by the operator
    start_cheat_caller_address(matchmaker, OWNER());
    pool.set_crowns(ALICE(), floor_of(10));
    pool.set_crowns(BOB(), floor_of(10));
    done(matchmaker);
    // The Tournament's registration (Monday)
    let gas = as_(tournament, ALICE());
    cup.register();
    budget(d, 1, "register to the Tournament", gas);
    done(tournament);
    as_(tournament, BOB());
    cup.register();
    done(tournament);
    // A guild, Alice its leader (level 2 at least), Bob a member; registered to the Joust
    let guilds = IGuildDispatcher { contract_address: guild };
    let gas = as_(guild, ALICE());
    let guild_id = guilds.create('Alpha', 0x08000000, 1, 0, 0);
    budget(d, 1, "create a guild", gas);
    done(guild);
    as_(guild, BOB());
    guilds.join(guild_id);
    done(guild);
    let gas = as_(guild, ALICE());
    joust.register(guild_id);
    budget(d, 0, "register to the Joust", gas);
    done(guild);
    // The Expedition: Monday's open and a move (test shortcut: a bag of straight roads)
    let voyage = d.at(VOYAGE);
    let expedition = IVoyageDispatcher { contract_address: voyage };
    straight_bag(voyage, selector!("bags"), array![KIND_EXPEDITION.into(), WEEK.into()], 42);
    let gas = as_(voyage, ALICE());
    expedition.open(WEEK);
    budget(d, 0, "open the Expedition", gas);
    done(voyage);
    let card = lowest_card(expedition.board(ALICE(), WEEK).hand.hand);
    let gas = as_(voyage, ALICE());
    expedition.play(card, 1, CENTER + 1, CENTER);
    budget(d, 0, "an Expedition move", gas);
    done(voyage);
    // The Masterpiece: Monday's open and a move (test shortcut: the day's cards straight roads)
    let masterpiece = d.at(MASTERPIECE);
    let wonder = IMasterpieceDispatcher { contract_address: masterpiece };
    straight_bag(
        masterpiece, selector!("day_bags"), array![KIND_MASTERPIECE.into(), WEEK.into(), 0], 12,
    );
    let gas = as_(masterpiece, ALICE());
    wonder.open(WEEK);
    budget(d, 0, "open the Masterpiece", gas);
    done(masterpiece);
    let gas = as_(masterpiece, ALICE());
    wonder.play(1, CENTER + 1, CENTER);
    budget(d, 0, "a Masterpiece move", gas);
    done(masterpiece);
    // The Colossus: the site opened and one board raised; test shortcut: the other twelve raised
    let colossus = d.at(COLOSSUS);
    let site = IColossusDispatcher { contract_address: colossus };
    let gas = as_(colossus, ALICE());
    site.open(WEEK);
    budget(d, 0, "open the Colossus", gas);
    done(colossus);
    let gas = as_(colossus, ALICE());
    site.raise(WEEK, 1);
    budget(d, 0, "raise a Colossus board", gas);
    done(colossus);
    raise_all(colossus);
    place_on_colossus(d, colossus);

    // Tuesday: the Tournament's draw
    at_time(on_day(WEEK, 1, 10));
    let gas = begin();
    cup.draw(WEEK);
    budget(d, 0, "draw the Tournament", gas);
    // Friday: the Joust's pairing; Saturday: Alice's game of the day, entered and recorded
    at_time(on_day(WEEK, 4, 10));
    let gas = begin();
    joust.pair(WEEK);
    budget(d, 0, "pair the Joust", gas);
    at_time(on_day(WEEK, 5, 10));
    let jousting = pack(Context { kind: KIND_JOUST, period: WEEK, sub: 5 });
    let gas = as_(trial, ALICE());
    let game_id = games.start(jousting);
    budget(d, 1, "start a Joust game", gas);
    done(trial);
    let gas = as_(trial, ALICE());
    games.surrender(game_id);
    budget(d, 1, "end a Joust game", gas);
    done(trial);
    // Sunday: the Tournament's final, each player's game entered and recorded
    let final = pack(Context { kind: KIND_TOURNAMENT, period: WEEK, sub: 6 });
    at_time(on_day(WEEK, 6, 100));
    let gas = as_(trial, ALICE());
    let game_id = games.start(final);
    budget(d, 1, "start a Tournament game", gas);
    done(trial);
    let gas = as_(trial, ALICE());
    games.surrender(game_id);
    budget(d, 1, "end a Tournament game", gas);
    done(trial);
    at_time(on_day(WEEK, 6, 200));
    as_(trial, BOB());
    let game_id = games.start(final);
    done(trial);
    as_(trial, BOB());
    games.surrender(game_id);
    done(trial);

    // The next Monday: every claim. Test shortcuts: the Expedition's total of a tier, the
    // Masterpiece's board counted
    at_time(on_day(WEEK + 1, 0, 100));
    write_expedition_total(voyage, ALICE(), 8_000);
    write_masterpiece_counted(masterpiece, ALICE(), 5_000);
    let before = cobbles(d, ALICE());
    let gas = as_(tournament, ALICE());
    let won = cup.claim(WEEK);
    budget(d, 1, "claim the Tournament", gas);
    done(tournament);
    assert(won == 300, 'no Tournament Cobbles');
    let gas = begin();
    joust.settle(WEEK, guild_id);
    budget(d, 0, "settle the Joust", gas);
    let gas = as_(guild, ALICE());
    let jousted = joust.claim(WEEK);
    budget(d, 1, "claim the Joust", gas);
    done(guild);
    assert(jousted > 0, 'no Joust Cobbles');
    let gas = as_(voyage, ALICE());
    let voyaged = expedition.claim(WEEK);
    budget(d, 1, "claim the Expedition", gas);
    done(voyage);
    assert(voyaged > 0, 'no Expedition Cobbles');
    let gas = as_(masterpiece, ALICE());
    let built = wonder.claim(WEEK);
    budget(d, 1, "claim the Masterpiece", gas);
    done(masterpiece);
    assert(built > 0, 'no Masterpiece Cobbles');
    let gas = as_(colossus, ALICE());
    let raised = site.claim(array![WEEK]);
    budget(d, 1, "claim the Colossus", gas);
    done(colossus);
    assert(raised > 0, 'no Colossus Cobbles');
    let total: u64 = (won + jousted + voyaged + built + raised).into();
    assert(cobbles(d, ALICE()) == before + total, 'claims not credited');
}

/// The four PvP dailies (one attack, one star, one win, one three-star attack), defined and listed
/// by the owner: the deployment's definitions are the deploy script's (#1200 keeps them there).
fn define_pvp_dailies(d: @Deployment) {
    let missions = d.at(MISSIONS);
    let admin = IMissionsDispatcher { contract_address: missions };
    let milestones = IMissionsMilestonesDispatcher { contract_address: missions };
    start_cheat_caller_address(missions, OWNER());
    let tasks = array![TASK_PVP_ATTACK, TASK_PVP_STARS, TASK_PVP_WIN, TASK_PVP_THREE_STARS];
    let mut id: u32 = 22;
    for task in tasks {
        let schedule = QuestSchedule { start: 0, end: 0, duration: 86400, interval: 86400 };
        admin
            .define_quest(
                id, schedule, array![QuestTask { task_id: task, total: 1 }].span(), array![].span(),
            );
        milestones.list_quest(id);
        id += 1;
    }
    done(missions);
}

/// The lowest card of a hand's bitmap.
fn lowest_card(hand: u64) -> u8 {
    let mut card: u8 = 0;
    let mut bit: u64 = 1;
    while hand & bit == 0 {
        card += 1;
        bit *= 2;
    }
    card
}

/// Test shortcut (`tests::colossus::raised_all`): every board of the week's site raised.
fn raise_all(colossus: ContractAddress) {
    let site = IColossusDispatcher { contract_address: colossus }.site(WEEK);
    let raised = paved::colossus::packing::Site { raised: 13, ..site };
    let slot = map_entry_address(selector!("col_sites"), array![WEEK.into()].span());
    store(colossus, slot, array![paved::colossus::packing::SitePacking::pack(raised)].span());
}

/// Alice lays one tile of her day's hand on the raised board 1: the first placement the contract
/// accepts, searched over her three cards, the four orientations and the board's cells.
#[feature("safe_dispatcher")]
fn place_on_colossus(d: @Deployment, colossus: ContractAddress) {
    let safe = IColossusSafeDispatcher { contract_address: colossus };
    let mut placed = false;
    let mut y: u32 = 0;
    while y != 9 && !placed {
        let mut x: u32 = 0;
        while x != 9 && !placed {
            let mut card: u8 = 0;
            while card != 3 && !placed {
                let mut o: u8 = 1;
                while o != 5 && !placed {
                    let gas = as_(colossus, ALICE());
                    if safe.place(1, card, o, x, y).is_ok() {
                        placed = true;
                        budget(d, 0, "a Colossus tile", gas);
                    }
                    done(colossus);
                    o += 1;
                }
                card += 1;
            }
            x += 1;
        }
        y += 1;
    }
    assert(placed, 'no Colossus tile placed');
}

/// Test shortcut (`tests::voyage::write_board`): `who`'s Expedition total of the week.
fn write_expedition_total(voyage: ContractAddress, who: ContractAddress, total: u32) {
    let board = IVoyageDispatcher { contract_address: voyage }.board(who, WEEK);
    let board = paved::expedition::packing::Board { total, ..board };
    let slot = map_entry_address(
        selector!("boards"), array![KIND_EXPEDITION.into(), who.into(), WEEK.into()].span(),
    );
    store(voyage, slot, array![paved::expedition::packing::BoardPacking::pack(board)].span());
}

/// Test shortcut (`gas::mp_counted`): `who`'s Masterpiece counted with `points` (size 9), and its
/// counter in the week's histogram.
fn write_masterpiece_counted(masterpiece: ContractAddress, who: ContractAddress, points: u32) {
    let mut board = IMasterpieceDispatcher { contract_address: masterpiece }.board(who, WEEK);
    let bucket = paved::masterpiece::rules::bucket_of(points);
    board.points = points;
    board.size = 9;
    board.bucket = bucket + 1;
    let slot = map_entry_address(selector!("masterpieces"), array![who.into(), WEEK.into()].span());
    store(masterpiece, slot, array![paved::masterpiece::packing::BoardPacking::pack(board)].span());
    let (index, _, _) = paved::masterpiece::histogram::slot_of(bucket);
    let slot = map_entry_address(selector!("histograms"), array![WEEK.into(), index.into()].span());
    let counter = *load(masterpiece, slot, 1).at(0);
    store(
        masterpiece,
        slot,
        array![paved::masterpiece::histogram::moved(counter, bucket, true)].span(),
    );
}
