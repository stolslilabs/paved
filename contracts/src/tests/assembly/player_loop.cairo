//! The player's loop on the whole set (#1200, D1), deployed and wired from the table
//! (`deploy_set`), in three tests a deployment (`play_days`, `play_cups`, `play_boards`): found a
//! village, save and activate a layout, attack, open and claim the chest, claim a milestone, play
//! the Puzzle and claim its day, buy a tile, upgrade the Town Hall, then a week of every weekly
//! event with the clock moved (register, play, claim): the Tournament, the Joust, the Expedition,
//! the Masterpiece and the Colossus. Every transaction is an entry point called as its player, in a
//! transaction of its own.
//!
//! **The call budget.** After each transaction, the calls it made between the game's contracts are
//! counted in snforge's call trace (`last_calls`: contract calls, not the library calls to
//! `Engine`; the VRF provider and the tokens apart, as the plan counts them) and compared with the
//! plan's budget (`docs/architecture/contracts-v2.md`, section 5, "Calls"; the as-built figures in
//! section 23).
//! A call added to a transaction fails this test.
//!
//! **Test shortcuts**, each named where it is made: what a test cannot reach in a few steps is
//! written in storage, as the feature's own tests do (an attack's deck, the XP of earlier play, an
//! event's bag, the Colossus's raised boards, a week's totals, the crowns of earlier play). No
//! stand-in: a village enters `Matchmaker`'s pool at its first activated layout, `Village` an
//! operator of `Matchmaker` by the table (#1330).

use core::num::traits::Zero;
use core::testing::get_available_gas;
use paved::attack::packing::pack as pack_attack;
use paved::colossus::grid::GridTrait;
use paved::colossus::rules::DISTRICT;
use paved::components::guild::{IGuildDispatcher, IGuildDispatcherTrait};
use paved::components::joust::{IJoustDispatcher, IJoustDispatcherTrait};
use paved::constants::CENTER;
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
use paved::systems::challenge::{IChallengeDispatcher, IChallengeDispatcherTrait};
use paved::systems::colossus::{IColossusDispatcher, IColossusDispatcherTrait};
use paved::systems::masterpiece::{IMasterpieceDispatcher, IMasterpieceDispatcherTrait};
use paved::systems::matchmaker::{IMatchmakerDispatcher, IMatchmakerDispatcherTrait, STATUS_PLAYER};
use paved::systems::missions::{
    IMissionsCobblesDispatcher, IMissionsCobblesDispatcherTrait, IMissionsMilestonesDispatcher,
    IMissionsMilestonesDispatcherTrait,
};
use paved::systems::tournament::{ITournamentDispatcher, ITournamentDispatcherTrait};
use paved::systems::trial::{
    IPuzzleDispatcher, IPuzzleDispatcherTrait, ITrialDispatcher, ITrialDispatcherTrait,
    ITrialSafeDispatcher, ITrialSafeDispatcherTrait,
};
use paved::systems::village::{IVillageDispatcher, IVillageDispatcherTrait};
use paved::systems::voyage::{IVoyageDispatcher, IVoyageDispatcherTrait};
use paved::tests::setup::setup::{ANYONE, PLAYER, fund, next_tx};
use paved::trial::context::{Context, KIND_JOUST, KIND_PUZZLE, KIND_TOURNAMENT, pack};
use paved::types::orientation::Orientation;
use paved::village::packing::{LayoutTile, ORIGIN, encode};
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

// The trace is read raw (`get_call_trace`'s serialization, snforge_std 0.64's `CallTrace`): only
// the lengths are read and every array skipped, so a read costs steps in the trace's calls, not in
// its felts. Deserializing it (`get_call_trace()`) after each transaction copies every calldata and
// result of the whole test each time: the test ran out of steps on it.

/// The index after the array whose length is at `at`.
fn after_array(trace: Span<felt252>, at: u32) -> u32 {
    let len: u32 = (*trace.at(at)).try_into().unwrap();
    at + 1 + len
}

/// The index after the call result at `at` (`Success(Array)`, or `Failure` of `Panic(Array)` or
/// `Error(ByteArray)`).
fn after_result(trace: Span<felt252>, at: u32) -> u32 {
    if *trace.at(at) == 0 {
        return after_array(trace, at + 1);
    }
    if *trace.at(at + 1) == 0 {
        return after_array(trace, at + 2);
    }
    // A ByteArray: its words, the pending word and its length
    after_array(trace, at + 2) + 2
}

/// The index after the call at `at`, and the calls between the game's contracts made under it (it
/// counted when `count_self`).
fn walk(d: @Deployment, trace: Span<felt252>, at: u32, count_self: bool) -> (u32, u32) {
    // The entry point: its type, selector, calldata, contract, caller, call type (0: a call)
    let after_calldata = after_array(trace, at + 2);
    let contract: ContractAddress = (*trace.at(after_calldata)).try_into().unwrap();
    let call = *trace.at(after_calldata + 2) == 0;
    let mut calls: u32 = if count_self && call && is_game(d, contract) {
        1
    } else {
        0
    };
    let nested: u32 = (*trace.at(after_calldata + 3)).try_into().unwrap();
    let mut next = after_calldata + 4;
    let mut i: u32 = 0;
    while i != nested {
        let (after, made) = walk(d, trace, next, true);
        calls += made;
        next = after;
        i += 1;
    }
    (after_result(trace, next), calls)
}

/// The calls between the game's contracts made by the test's last call to a contract.
fn last_calls(d: @Deployment) -> u32 {
    let raw = starknet::testing::cheatcode::<'get_call_trace'>(array![].span());
    assert(*raw.at(0) == 0, 'get_call_trace failed');
    let trace = raw.slice(1, raw.len() - 1);
    // The test's own call: skip its entry point, then every call but the last
    let after_calldata = after_array(trace, 2);
    let nested: u32 = (*trace.at(after_calldata + 3)).try_into().unwrap();
    let mut next = after_calldata + 4;
    let mut i: u32 = 0;
    while i + 1 < nested {
        next = skip(trace, next);
        i += 1;
    }
    let (_, made) = walk(d, trace, next, false);
    made
}

/// The index after the call at `at`, counting nothing.
fn skip(trace: Span<felt252>, at: u32) -> u32 {
    let after_calldata = after_array(trace, at + 2);
    let nested: u32 = (*trace.at(after_calldata + 3)).try_into().unwrap();
    let mut next = after_calldata + 4;
    let mut i: u32 = 0;
    while i != nested {
        next = skip(trace, next);
        i += 1;
    }
    after_result(trace, next)
}

/// Asserts that the last transaction (the test's last call to a contract) made `budget` calls
/// between the game's contracts, and prints them with its L2 gas since `start` (`as_`, `begin`:
/// the one call, as `tests/gas.cairo` measures it; the as-built table of contracts-v2.md, 23).
fn budget(d: @Deployment, budget: u32, label: ByteArray, start: u128) {
    let used = start - get_available_gas();
    let made = last_calls(d);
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

/// Test shortcut: `who`'s crowns set to `crowns` (the crowns of earlier play), through
/// `Matchmaker.set_crowns` called as `Arena`, an operator of the table (the crowns live in three
/// components' storage: the call writes them consistently).
fn give_crowns(d: @Deployment, who: ContractAddress, crowns: u32) {
    let matchmaker = d.at(MATCHMAKER);
    start_cheat_caller_address(matchmaker, d.at(ARENA));
    IMatchmakerDispatcher { contract_address: matchmaker }.set_crowns(who, crowns);
    stop_cheat_caller_address(matchmaker);
}

/// Asserts that `who` is a player of `Matchmaker`'s pool.
fn assert_in_pool(d: @Deployment, who: ContractAddress) {
    let status = IMatchmakerDispatcher { contract_address: d.at(MATCHMAKER) }.village(who).status;
    assert(status == STATUS_PLAYER, 'not in the pool');
}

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

// Three tests a deployment, each on a fresh one: the days (found to the Town Hall), the cups and
// the boards of the week. One test for the whole loop ran at about 11.2 million Cairo steps
// (`snforge test --tracked-resource cairo-steps --detailed-resources`), over snforge's ceiling of a
// test: the contracts' steps count in it, not the test's alone.

#[test]
fn test_assembly_days_within_the_call_budget() {
    at_time(on_day(WEEK - 1, 0, 100));
    play_days(@deploy_set(true));
}

/// The loop on a deployment without the Challenge, PAVED and the Vault: it needs none of them.
#[test]
fn test_assembly_days_without_the_economy() {
    at_time(on_day(WEEK - 1, 0, 100));
    play_days(@without_the_economy());
}

#[test]
fn test_assembly_cups_within_the_call_budget() {
    at_time(on_day(WEEK - 1, 0, 100));
    play_cups(@deploy_set(true));
}

#[test]
fn test_assembly_cups_without_the_economy() {
    at_time(on_day(WEEK - 1, 0, 100));
    play_cups(@without_the_economy());
}

#[test]
fn test_assembly_boards_within_the_call_budget() {
    at_time(on_day(WEEK - 1, 0, 100));
    play_boards(@deploy_set(true));
}

#[test]
fn test_assembly_boards_without_the_economy() {
    at_time(on_day(WEEK - 1, 0, 100));
    play_boards(@without_the_economy());
}

fn without_the_economy() -> Deployment {
    let d = deploy_set(false);
    assert(d.at(CHALLENGE).is_zero() && d.at(ECONOMY).is_zero(), 'an economy contract');
    d
}

/// Steps 1 to 8 of the loop: found a village, save and activate a layout, attack, open and claim
/// the chest, claim the day's milestone, play and claim the Puzzle, buy a tile, upgrade the Town
/// Hall.
fn play_days(d: @Deployment) {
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
    // test shortcut gives him), each closing one of the Town Hall's roads. The first activation
    // joins the village to `Matchmaker`'s pool (#1330), a later one makes no call
    let villages = IVillageDispatcher { contract_address: village };
    let gas = as_(village, ALICE());
    villages.save_layout(0, encode(array![].span()).span());
    budget(d, 1, "save a layout", gas);
    done(village);
    let gas = as_(village, ALICE());
    villages.activate_layout(0);
    budget(d, 1, "activate the first layout", gas);
    done(village);
    assert_in_pool(d, ALICE());
    let gas = as_(village, ALICE());
    villages.activate_layout(0);
    budget(d, 0, "activate a layout", gas);
    done(village);
    give_stops(d, BOB());
    as_(village, BOB());
    villages.save_layout(0, encode(array![cell(17, 1, 1, -1), cell(17, 1, -1, 1)].span()).span());
    villages.activate_layout(0);
    done(village);
    assert_in_pool(d, BOB());

    // 3. Attack. Thursday: the initial shields are down; both at 1,000 crowns (test shortcut)
    let pool = IMatchmakerDispatcher { contract_address: matchmaker };
    at_time(on_day(WEEK - 1, 3, 100));
    pool.release_shields(2);
    give_crowns(d, ALICE(), 1000);
    give_crowns(d, BOB(), 1000);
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

    // 7. The day's milestone: the attack completed the deployment's four PvP dailies (quests.json)
    let day: u64 = on_day(WEEK - 1, 3, 0) / DAY_S;
    let before = cobbles(d, ALICE());
    let milestones = IMissionsMilestonesDispatcher { contract_address: missions };
    let gas = as_(missions, ALICE());
    milestones.claim_milestone(1, day, 0);
    budget(d, 1, "claim a milestone", gas);
    done(missions);
    assert(cobbles(d, ALICE()) == before + 10, 'no milestone Cobbles');

    // 7b. With the economy, a quest: a paid game of the Challenge (its Daily Run), surrendered,
    // then the quest's Cobbles claimed
    if *d.economy {
        let challenge = d.at(CHALLENGE);
        fund(d.at(FAUCET), challenge, ALICE());
        let paid = IChallengeDispatcher { contract_address: challenge };
        start_cheat_caller_address(challenge, ALICE());
        let game_id = paid.spawn(1, Zero::zero(), 0);
        paid.surrender(game_id);
        stop_cheat_caller_address(challenge);
        let before = cobbles(d, ALICE());
        let gas = as_(missions, ALICE());
        IMissionsCobblesDispatcher { contract_address: missions }.claim_quest(1, day);
        budget(d, 1, "claim a quest", gas);
        done(missions);
        assert(cobbles(d, ALICE()) == before + 5, 'no quest Cobbles');
    }

    // 8. The Puzzle: the day's game played and ended, its day claimed the next day
    let games = ITrialDispatcher { contract_address: trial };
    let puzzle = pack(Context { kind: KIND_PUZZLE, period: day.try_into().unwrap(), sub: 0 });
    let gas = as_(trial, ALICE());
    let game_id = games.start(puzzle);
    budget(d, 0, "start a Puzzle game", gas);
    done(trial);
    trial_build(d, trial, ALICE(), game_id, "a Puzzle build");
    trial_discard(d, trial, ALICE(), game_id, "a Puzzle discard");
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

    // 5b. Buy the second layout slot (100 Cobbles)
    let gas = as_(account, ALICE());
    estate.buy_layout_slot(1, 100);
    budget(d, 0, "buy a layout slot", gas);
    done(account);

    // 6. Upgrade the Town Hall. Test shortcut: the XP of earlier play (level 3)
    give_xp(d, ALICE(), 300);
    let gas = as_(account, ALICE());
    estate.upgrade_town_hall(town_hall_price(1));
    budget(d, 0, "upgrade the Town Hall", gas);
    done(account);
}

/// The players of a week: both founded, each with its Town Hall alone saved and activated, which
/// joins it to the pool (#1330); Alice at level 3 (test shortcut: the XP of earlier play), so she
/// may create a guild and claim the boards' tiers. Then the clock on the Monday of WEEK.
fn week_players(d: @Deployment) {
    let account = d.at(ACCOUNT);
    let village = d.at(VILLAGE);
    let estate = IAccountEstateDispatcher { contract_address: account };
    let villages = IVillageDispatcher { contract_address: village };
    for who in array![ALICE(), BOB()] {
        as_(account, who);
        estate.found();
        done(account);
        as_(village, who);
        villages.save_layout(0, encode(array![].span()).span());
        villages.activate_layout(0);
        done(village);
        assert_in_pool(d, who);
    }
    give_xp(d, ALICE(), 300);
    at_time(on_day(WEEK, 0, 100));
}

/// Step 9 of the loop, the cups: the Tournament and the Joust, registered, played and claimed.
fn play_cups(d: @Deployment) {
    week_players(d);
    let trial = d.at(TRIAL);
    let games = ITrialDispatcher { contract_address: trial };
    let tournament = d.at(TOURNAMENT);
    let guild = d.at(GUILD);
    let cup = ITournamentDispatcher { contract_address: tournament };
    let joust = IJoustDispatcher { contract_address: guild };
    // Both players in Gold (the same group), test shortcut
    give_crowns(d, ALICE(), floor_of(10));
    give_crowns(d, BOB(), floor_of(10));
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
    trial_build(d, trial, ALICE(), game_id, "a Joust build");
    trial_discard(d, trial, ALICE(), game_id, "a Joust discard");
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
    trial_build(d, trial, ALICE(), game_id, "a Tournament build");
    trial_discard(d, trial, ALICE(), game_id, "a Tournament discard");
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

    // The next Monday: the claims
    at_time(on_day(WEEK + 1, 0, 100));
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
    let total: u64 = (won + jousted).into();
    assert(cobbles(d, ALICE()) == before + total, 'claims not credited');
}

/// Step 9 of the loop, the boards: the Expedition, the Masterpiece and the Colossus, opened,
/// played and claimed.
fn play_boards(d: @Deployment) {
    week_players(d);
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

    // The next Monday: the claims. Test shortcuts: the Expedition's total of a tier, the
    // Masterpiece's board counted
    at_time(on_day(WEEK + 1, 0, 100));
    write_expedition_total(voyage, ALICE(), 8_000);
    write_masterpiece_counted(masterpiece, ALICE(), 5_000);
    let before = cobbles(d, ALICE());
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
    let total: u64 = (voyaged + built + raised).into();
    assert(cobbles(d, ALICE()) == before + total, 'claims not credited');
}

/// `who` discards the tile in hand of a Trial game: a move that does not end it, no call.
fn trial_discard(
    d: @Deployment, trial: ContractAddress, who: ContractAddress, game_id: u32, label: ByteArray,
) {
    let gas = as_(trial, who);
    ITrialDispatcher { contract_address: trial }.discard(game_id);
    budget(d, 0, label, gas);
    done(trial);
}

/// `who` builds the tile in hand of a Trial game beside the start tile: the first of the four
/// cells around it and the four orientations that the game accepts (at most 16 tries, each a
/// transaction of its own). A move that does not end the game, no call.
#[feature("safe_dispatcher")]
fn trial_build(
    d: @Deployment, trial: ContractAddress, who: ContractAddress, game_id: u32, label: ByteArray,
) {
    let safe = ITrialSafeDispatcher { contract_address: trial };
    let cells = array![
        (CENTER, CENTER + 1), (CENTER + 1, CENTER), (CENTER, CENTER - 1), (CENTER - 1, CENTER),
    ];
    let orientations = array![
        Orientation::North, Orientation::East, Orientation::South, Orientation::West,
    ];
    let mut built = false;
    for (x, y) in cells {
        for orientation in orientations.span() {
            if !built {
                let gas = as_(trial, who);
                if safe.build(game_id, *orientation, x, y).is_ok() {
                    built = true;
                    budget(d, 0, label.clone(), gas);
                }
                done(trial);
            }
        }
    }
    assert(built, 'no Trial tile built');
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

/// Alice lays one tile of her day's hand on the raised board 1: the first placement the board's
/// rules accept (`GridTrait::refusal`, the contract's own check), searched here over her three
/// cards, the four orientations and the board's cells, then sent once. A search through the
/// contract would leave each refused try in the call trace, which `budget` reads after every
/// transaction.
fn place_on_colossus(d: @Deployment, colossus: ContractAddress) {
    let site = IColossusDispatcher { contract_address: colossus };
    let size: u32 = DISTRICT.into();
    let mut grid = GridTrait::new(size);
    let cells = site.cells(WEEK, 1);
    let mut at: u32 = 0;
    for code in cells.span() {
        if *code != 0 {
            grid.set(at, *code);
        }
        at += 1;
    }
    let hand = site.hand(ALICE(), WEEK, 0);
    let mut found: Option<(u8, u8, u32)> = Option::None;
    let mut cell: u32 = 0;
    while cell != size * size && found.is_none() {
        let mut card: u32 = 0;
        while card != hand.len() && found.is_none() {
            let mut o: u8 = 1;
            while o != 5 && found.is_none() {
                if grid.refusal(*hand.at(card), o, cell) == 0 {
                    found = Option::Some((card.try_into().unwrap(), o, cell));
                }
                o += 1;
            }
            card += 1;
        }
        cell += 1;
    }
    let (card, o, cell) = found.expect('no Colossus tile to lay');
    let gas = as_(colossus, ALICE());
    site.place(1, card, o, cell % size, cell / size);
    budget(d, 0, "a Colossus tile", gas);
    done(colossus);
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
