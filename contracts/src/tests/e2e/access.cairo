//! Access control of the native contracts (phase P2): the owner set at deployment, and players who
//! only act on their own game. Rules: `docs/architecture/native-storage.md`.

// `Challenge`'s wiring and pause events are `ChallengeComponent`'s since #1211, emitted flat: same
// names, keys and data
use paved::components::challenge::ChallengeComponent::Event as ChallengeEvent;
use paved::components::ownable::{
    IOwnableDispatcher, IOwnableDispatcherTrait, IOwnableSafeDispatcher,
    IOwnableSafeDispatcherTrait, OwnableComponent,
};
use paved::constants;
use paved::engine::{IEngineHostDispatcher, IEngineHostDispatcherTrait};
use paved::mocks::account::{IMockAccountDispatcher, IMockAccountDispatcherTrait};
use paved::models::tile::CENTER;
use paved::systems::account::{
    IAccountDispatcher, IAccountDispatcherTrait, IAccountSafeDispatcher,
    IAccountSafeDispatcherTrait,
};
use paved::systems::challenge::{
    Challenge, CollectionSet, EconomySet, IChallengeSafeDispatcher, IChallengeSafeDispatcherTrait,
    IChallengeWiringDispatcher, IChallengeWiringDispatcherTrait, Wiring,
};
use paved::systems::collection::{IERC721SoulboundDispatcher, IERC721SoulboundDispatcherTrait};
use paved::systems::economy::IEconomyDispatcherTrait;
use paved::systems::missions::{
    IMissionsDispatcher, IMissionsDispatcherTrait, IMissionsSafeDispatcher,
    IMissionsSafeDispatcherTrait,
};
use paved::tests::ledger::deploy_ledger;
use paved::tests::setup::setup;
use paved::tests::setup::setup::{
    ANYONE, IChallengeDispatcherTrait, IERC20DispatcherTrait, NOONE, OWNER, PLAYER, SOMEONE,
    TestStoreTrait,
};
use paved::types::mode::Mode;
use paved::types::orientation::Orientation;
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, declare, spy_events,
    start_cheat_caller_address, stop_cheat_caller_address,
};
use starknet::ContractAddress;

fn ownables(systems: @setup::Systems) -> Array<IOwnableDispatcher> {
    array![
        IOwnableDispatcher { contract_address: *systems.challenge.contract_address },
        IOwnableDispatcher { contract_address: *systems.missions.contract_address },
        IOwnableDispatcher { contract_address: *systems.account.contract_address },
        IOwnableDispatcher { contract_address: *systems.economy.contract_address },
        IOwnableDispatcher { contract_address: *systems.collection.contract_address },
        IOwnableDispatcher { contract_address: systems.economy.addresses().vault },
    ]
}

#[test]
#[available_gas(l2_gas: 66648226)]
fn test_access_owner_is_set_at_deployment() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    for ownable in ownables(@systems) {
        assert(ownable.owner() == OWNER(), 'Access: owner');
    }
}

fn propose(ownable: IOwnableDispatcher, from: ContractAddress, to: ContractAddress) {
    start_cheat_caller_address(ownable.contract_address, from);
    ownable.transfer_ownership(to);
    stop_cheat_caller_address(ownable.contract_address);
}

fn accept(ownable: IOwnableDispatcher, caller: ContractAddress) {
    start_cheat_caller_address(ownable.contract_address, caller);
    ownable.accept_ownership();
    stop_cheat_caller_address(ownable.contract_address);
}

#[test]
#[available_gas(l2_gas: 76294362)]
fn test_access_transfer_ownership_only_proposes() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    for ownable in ownables(@systems) {
        let mut spy = spy_events();
        propose(ownable, OWNER(), ANYONE());
        assert(ownable.owner() == OWNER(), 'Access: owner unchanged');
        assert(ownable.pending_owner() == ANYONE(), 'Access: pending owner');
        let event = OwnableComponent::Event::OwnershipTransferStarted(
            OwnableComponent::OwnershipTransferStarted {
                previous_owner: OWNER(), new_owner: ANYONE(),
            },
        );
        spy.assert_emitted(@array![(ownable.contract_address, event)]);
    }
}

#[test]
#[available_gas(l2_gas: 79480559)]
fn test_access_pending_owner_accepts_ownership() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    for ownable in ownables(@systems) {
        propose(ownable, OWNER(), ANYONE());
        let mut spy = spy_events();
        accept(ownable, ANYONE());
        assert(ownable.owner() == ANYONE(), 'Access: new owner');
        assert(ownable.pending_owner() == 0.try_into().unwrap(), 'Access: pending cleared');
        let event = OwnableComponent::Event::OwnershipTransferred(
            OwnableComponent::OwnershipTransferred { previous_owner: OWNER(), new_owner: ANYONE() },
        );
        spy.assert_emitted(@array![(ownable.contract_address, event)]);
    }
}

#[test]
#[available_gas(l2_gas: 68546703)]
fn test_access_new_owner_holds_the_power() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let ownable = IOwnableDispatcher { contract_address: systems.missions.contract_address };
    propose(ownable, OWNER(), ANYONE());
    accept(ownable, ANYONE());
    // The new owner proposes in turn.
    propose(ownable, ANYONE(), NOONE());
    assert(ownable.pending_owner() == NOONE(), 'Access: new owner proposes');
}

#[test]
#[should_panic(expected: 'Ownable: caller is not owner')]
fn test_access_old_owner_cannot_transfer_after_accept() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let ownable = IOwnableDispatcher { contract_address: systems.missions.contract_address };
    propose(ownable, OWNER(), ANYONE());
    accept(ownable, ANYONE());
    propose(ownable, OWNER(), NOONE());
}

#[test]
#[should_panic(expected: 'Ownable: caller not pending')]
fn test_access_accept_ownership_reverts_for_wrong_caller() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let ownable = IOwnableDispatcher { contract_address: systems.challenge.contract_address };
    propose(ownable, OWNER(), ANYONE());
    accept(ownable, NOONE());
}

#[test]
#[should_panic(expected: 'Ownable: caller not pending')]
fn test_access_accept_ownership_reverts_for_the_owner_itself() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let ownable = IOwnableDispatcher { contract_address: systems.challenge.contract_address };
    propose(ownable, OWNER(), ANYONE());
    accept(ownable, OWNER());
}

#[test]
#[should_panic(expected: 'Ownable: caller not pending')]
fn test_access_accept_ownership_reverts_without_proposal() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let ownable = IOwnableDispatcher { contract_address: systems.missions.contract_address };
    accept(ownable, ANYONE());
}

#[test]
#[should_panic(expected: 'Ownable: caller not pending')]
fn test_access_accept_ownership_twice_reverts() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let ownable = IOwnableDispatcher { contract_address: systems.missions.contract_address };
    propose(ownable, OWNER(), ANYONE());
    accept(ownable, ANYONE());
    // The pending owner was cleared by the first accept.
    accept(ownable, ANYONE());
}

#[test]
#[should_panic(expected: 'Ownable: caller not pending')]
fn test_access_new_proposal_overwrites_the_pending_owner() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let ownable = IOwnableDispatcher { contract_address: systems.missions.contract_address };
    propose(ownable, OWNER(), ANYONE());
    propose(ownable, OWNER(), NOONE());
    assert(ownable.pending_owner() == NOONE(), 'Access: pending overwritten');
    // The first candidate can no longer accept.
    accept(ownable, ANYONE());
}

#[test]
#[available_gas(l2_gas: 68140683)]
fn test_access_overwriting_proposal_lets_the_second_candidate_accept() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let ownable = IOwnableDispatcher { contract_address: systems.missions.contract_address };
    propose(ownable, OWNER(), ANYONE());
    propose(ownable, OWNER(), NOONE());
    accept(ownable, NOONE());
    assert(ownable.owner() == NOONE(), 'Access: second candidate owns');
}

#[test]
#[should_panic(expected: 'Ownable: new owner is zero')]
fn test_access_transfer_ownership_reverts_to_zero() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let ownable = IOwnableDispatcher { contract_address: systems.missions.contract_address };
    start_cheat_caller_address(ownable.contract_address, OWNER());
    ownable.transfer_ownership(0.try_into().unwrap());
}

/// Any account may play (D-25): an address that never registered anywhere, only funded, spawns a
/// paid game that is its own (its id is the address), minted to it, and plays it.
#[test]
fn test_access_daily_spawn_by_an_unregistered_address() {
    let (store, systems, _) = setup::spawn_game(Mode::None);
    let stranger: ContractAddress = 'STRANGER'.try_into().unwrap();
    let challenge = systems.challenge.contract_address;
    let usdc = systems.economy.addresses().usdc;
    setup::fund(usdc, challenge, stranger);
    start_cheat_caller_address(challenge, stranger);
    let game_id = systems.challenge.spawn(1, core::num::traits::Zero::zero(), 0);
    assert(store.game(game_id).player_id == stranger.into(), 'Access: stranger game');
    let erc721 = IERC721SoulboundDispatcher {
        contract_address: systems.collection.contract_address,
    };
    assert(erc721.owner_of(game_id.into()) == stranger, 'Access: stranger token');
    systems.challenge.surrender(game_id);
    assert(store.game(game_id).over, 'Access: stranger over');
}


/// A registration in the old registry (now a mock, P-53 ruling 5) changes nothing for `Daily`
/// (D-25 E): PLAYER is registered and STRANGER is not; each spawns, and each, named as the other's
/// referrer, is paid the same 5 % of 2 USDC.
#[test]
fn test_access_a_registration_changes_nothing() {
    let (_, systems, context) = setup::spawn_game(Mode::None);
    let registry = IMockAccountDispatcher { contract_address: deploy_mock_account() };
    start_cheat_caller_address(registry.contract_address, PLAYER());
    registry.register('PLAYER');
    stop_cheat_caller_address(registry.contract_address);
    let stranger: ContractAddress = 'STRANGER'.try_into().unwrap();
    assert(registry.player(PLAYER().into()) == 'PLAYER', 'Mock: registered');
    assert(registry.player(stranger.into()) == 0, 'Mock: stranger registered');
    let challenge = systems.challenge.contract_address;
    let token = context.token;
    setup::fund(token.contract_address, challenge, stranger);
    // [Registered] pays the unregistered referrer
    start_cheat_caller_address(challenge, PLAYER());
    systems.challenge.spawn(1, stranger, 0);
    assert(token.balance_of(stranger) - setup::FUNDS == 100_000, 'Mock: stranger not paid');
    // [Unregistered] pays the registered referrer
    let before = token.balance_of(PLAYER());
    start_cheat_caller_address(challenge, stranger);
    systems.challenge.spawn(1, PLAYER(), 0);
    assert(token.balance_of(PLAYER()) - before == 100_000, 'Mock: player not paid');
}

fn deploy_mock_account() -> ContractAddress {
    let class = declare("MockAccount").unwrap().contract_class();
    let (address, _) = class.deploy(@array![]).unwrap();
    address
}

#[test]
#[should_panic(expected: 'Builder: does not exist')]
fn test_access_daily_build_reverts_on_another_players_game() {
    let (_, systems, context) = setup::spawn_game(Mode::Challenge);
    start_cheat_caller_address(systems.challenge.contract_address, NOONE());
    systems.challenge.build(context.game_id, Orientation::North, CENTER, CENTER + 1);
}

#[test]
#[should_panic(expected: 'Builder: does not exist')]
fn test_access_daily_discard_reverts_on_another_players_game() {
    let (_, systems, context) = setup::spawn_game(Mode::Challenge);
    start_cheat_caller_address(systems.challenge.contract_address, NOONE());
    systems.challenge.discard(context.game_id);
}

#[test]
#[should_panic(expected: 'Builder: does not exist')]
fn test_access_daily_surrender_reverts_on_another_players_game() {
    let (_, systems, context) = setup::spawn_game(Mode::Challenge);
    start_cheat_caller_address(systems.challenge.contract_address, NOONE());
    systems.challenge.surrender(context.game_id);
}


/// A non-zero address for the constructor checks, which do not call `Missions`.
const MISSIONS: felt252 = 'missions';

/// A non-zero class hash for the constructor checks that revert before the engine's is read.
const ENGINE: felt252 = 'engine';

/// The first felt of the panic raised by the constructor of `name` deployed with `calldata`.
fn constructor_panic(name: ByteArray, calldata: Array<felt252>) -> felt252 {
    let class = declare(name).unwrap().contract_class();
    let panic = class.deploy(@calldata).unwrap_err();
    *panic.at(0)
}

#[test]
// #1211: +98,870, measured (the constructor of `Challenge` on `Engine`, its revert unchanged)
#[available_gas(l2_gas: 583645)]
fn test_access_daily_constructor_reverts_on_zero_token() {
    let owner: felt252 = OWNER().into();
    assert(
        constructor_panic(
            "Challenge", array![owner, 0, MISSIONS, ENGINE],
        ) == 'Challenge: token is zero',
        'Access: token',
    );
}

#[test]
// #1211: +98,870, measured (the constructor of `Challenge` on `Engine`, its revert unchanged)
#[available_gas(l2_gas: 584275)]
fn test_access_daily_constructor_reverts_on_zero_setup() {
    let owner: felt252 = OWNER().into();
    let token: felt252 = ANYONE().into();
    assert(
        constructor_panic(
            "Challenge", array![owner, token, 0, ENGINE],
        ) == 'Challenge: missions is zero',
        'Access: challenge missions',
    );
}

/// `Daily`'s `Missions` is the owner's to set (an upgrade in place does not run the constructor):
/// never zero, and it emits `MissionsSet`.
#[test]
fn test_access_daily_owner_sets_the_setup() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let challenge = systems.challenge.contract_address;
    let admin = IChallengeWiringDispatcher { contract_address: challenge };
    assert(admin.missions() == systems.missions.contract_address, 'Access: missions at deploy');
    let mut spy = spy_events();
    start_cheat_caller_address(challenge, OWNER());
    admin.set_missions(SOMEONE());
    stop_cheat_caller_address(challenge);
    assert(admin.missions() == SOMEONE(), 'Access: missions set');
    spy
        .assert_emitted(
            @array![
                (
                    challenge,
                    ChallengeEvent::MissionsSet(
                        paved::systems::challenge::MissionsSet { missions: SOMEONE() },
                    ),
                ),
            ],
        );
}

#[test]
#[should_panic(expected: 'Ownable: caller is not owner')]
fn test_access_daily_set_setup_reverts_for_a_player() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let challenge = systems.challenge.contract_address;
    start_cheat_caller_address(challenge, PLAYER());
    IChallengeWiringDispatcher { contract_address: challenge }.set_missions(SOMEONE());
}

#[test]
#[should_panic(expected: 'Challenge: missions is zero')]
fn test_access_daily_set_setup_reverts_on_zero() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let challenge = systems.challenge.contract_address;
    start_cheat_caller_address(challenge, OWNER());
    IChallengeWiringDispatcher { contract_address: challenge }
        .set_missions(core::num::traits::Zero::zero());
}


#[test]
#[available_gas(l2_gas: 1754382)]
fn test_access_constructors_revert_on_zero_owner() {
    let token: felt252 = ANYONE().into();
    assert(
        constructor_panic("Missions", array![0]) == 'Ownable: new owner is zero',
        'Access: missions owner',
    );
    assert(
        constructor_panic("Account", array![0]) == 'Ownable: new owner is zero',
        'Access: account owner',
    );
    assert(
        constructor_panic(
            "Challenge", array![0, token, MISSIONS, ENGINE],
        ) == 'Ownable: new owner is zero',
        'Access: challenge owner',
    );
}


/// A game whose player is 0 can never be acted on: `builder_of` gives player 0 no builder, so
/// `surrender`, `discard` and `build` revert before `end_in_day`. The game is forced, since the
/// token refuses the zero address before a game of player 0 can be paid for (`ERC20: mint to 0`).
#[test]
#[should_panic(expected: 'Builder: does not exist')]
fn test_access_daily_player_zero_cannot_end_its_game() {
    let (store, systems, context) = setup::spawn_game(Mode::Challenge);
    let mut game = store.game(context.game_id);
    game.player_id = 0;
    store.set_game(game);
    let zero: ContractAddress = 0.try_into().unwrap();
    start_cheat_caller_address(systems.challenge.contract_address, zero);
    systems.challenge.surrender(context.game_id);
}

// Challenge's wiring (D-25 E; `Setup`'s until #1182): the owner sets each address once, never
// zero; `wiring` reads both

/// A fresh `Challenge` of `OWNER`, its wiring not set.
fn fresh_setup() -> IChallengeWiringDispatcher {
    let class = declare("Challenge").unwrap().contract_class();
    let owner: felt252 = OWNER().into();
    let token: felt252 = ANYONE().into();
    let (address, _) = class
        .deploy(@array![owner, token, MISSIONS, setup::engine_class()])
        .unwrap();
    IChallengeWiringDispatcher { contract_address: address }
}

fn ECONOMY() -> ContractAddress {
    'ECONOMY'.try_into().unwrap()
}

fn COLLECTION() -> ContractAddress {
    'COLLECTION'.try_into().unwrap()
}

fn zero() -> ContractAddress {
    core::num::traits::Zero::zero()
}

#[test]
#[should_panic(expected: 'Ownable: caller is not owner')]
fn test_access_setup_set_economy_reverts_for_non_owner() {
    let setup = fresh_setup();
    start_cheat_caller_address(setup.contract_address, ANYONE());
    setup.set_economy(ECONOMY());
}

#[test]
#[should_panic(expected: 'Challenge: economy already set')]
fn test_access_setup_set_economy_reverts_twice() {
    let setup = fresh_setup();
    start_cheat_caller_address(setup.contract_address, OWNER());
    setup.set_economy(ECONOMY());
    setup.set_economy(ANYONE());
}

#[test]
#[should_panic(expected: 'Challenge: economy is zero')]
fn test_access_setup_set_economy_reverts_on_zero() {
    let setup = fresh_setup();
    start_cheat_caller_address(setup.contract_address, OWNER());
    setup.set_economy(zero());
}

#[test]
fn test_access_setup_set_economy_emits_economy_set() {
    let setup = fresh_setup();
    assert(setup.wiring() == Wiring { economy: zero(), collection: zero() }, 'Wiring: before');
    let mut spy = spy_events();
    start_cheat_caller_address(setup.contract_address, OWNER());
    setup.set_economy(ECONOMY());
    assert(
        setup.wiring() == Wiring { economy: ECONOMY(), collection: zero() },
        'Wiring: economy after',
    );
    spy
        .assert_emitted(
            @array![
                (
                    setup.contract_address,
                    ChallengeEvent::EconomySet(EconomySet { economy: ECONOMY() }),
                ),
            ],
        );
}

#[test]
#[should_panic(expected: 'Ownable: caller is not owner')]
fn test_access_setup_set_collection_reverts_for_non_owner() {
    let setup = fresh_setup();
    start_cheat_caller_address(setup.contract_address, ANYONE());
    setup.set_collection(COLLECTION());
}

#[test]
#[should_panic(expected: 'Challenge: collection is set')]
fn test_access_setup_set_collection_reverts_twice() {
    let setup = fresh_setup();
    start_cheat_caller_address(setup.contract_address, OWNER());
    setup.set_collection(COLLECTION());
    setup.set_collection(ANYONE());
}

#[test]
#[should_panic(expected: 'Challenge: collection is zero')]
fn test_access_setup_set_collection_reverts_on_zero() {
    let setup = fresh_setup();
    start_cheat_caller_address(setup.contract_address, OWNER());
    setup.set_collection(zero());
}

#[test]
fn test_access_setup_set_collection_emits_collection_set() {
    let setup = fresh_setup();
    let mut spy = spy_events();
    start_cheat_caller_address(setup.contract_address, OWNER());
    setup.set_collection(COLLECTION());
    assert(
        setup.wiring() == Wiring { economy: zero(), collection: COLLECTION() },
        'Wiring: collection after',
    );
    spy
        .assert_emitted(
            @array![
                (
                    setup.contract_address,
                    ChallengeEvent::CollectionSet(CollectionSet { collection: COLLECTION() }),
                ),
            ],
        );
}

/// The pending owner holds no power over the wiring before it accepts.
#[test]
#[should_panic(expected: 'Ownable: caller is not owner')]
fn test_access_setup_wiring_reverts_for_the_pending_owner() {
    let setup = fresh_setup();
    propose(IOwnableDispatcher { contract_address: setup.contract_address }, OWNER(), ANYONE());
    start_cheat_caller_address(setup.contract_address, ANYONE());
    setup.set_economy(ECONOMY());
}

/// The deployment's wiring, read back through the one view.
#[test]
fn test_access_setup_wiring_of_the_deployment() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    assert(
        IChallengeWiringDispatcher { contract_address: systems.challenge.contract_address }
            .wiring() == Wiring {
                economy: systems.economy.contract_address,
                collection: systems.collection.contract_address,
            },
        'Wiring: deployment wiring',
    );
}

/// `Account`'s wiring (#1182): the `Economy` of the packs, the owner's, once, never zero.
#[test]
#[feature("safe_dispatcher")]
fn test_access_account_set_economy_once_by_the_owner() {
    let (_, account) = deploy_ledger();
    let safe = IAccountSafeDispatcher { contract_address: account };
    start_cheat_caller_address(account, ANYONE());
    assert(
        *safe.set_economy(ECONOMY()).unwrap_err().at(0) == 'Ownable: caller is not owner',
        'Access: account not owner',
    );
    start_cheat_caller_address(account, OWNER());
    assert(*safe.set_economy(zero()).unwrap_err().at(0) == 'Setup: economy is zero', 'zero');
    safe.set_economy(ECONOMY()).unwrap();
    assert(*safe.set_economy(ANYONE()).unwrap_err().at(0) == 'Setup: economy already set', 'set');
    assert(IAccountDispatcher { contract_address: account }.economy() == ECONOMY(), 'economy');
}

/// `Missions`' wiring (#1182): the purse it credits, the owner's, once, never zero.
#[test]
#[feature("safe_dispatcher")]
fn test_access_missions_set_purse_once_by_the_owner() {
    let class = declare("Missions").unwrap().contract_class();
    let (missions, _) = class.deploy(@array![OWNER().into()]).unwrap();
    let safe = IMissionsSafeDispatcher { contract_address: missions };
    start_cheat_caller_address(missions, ANYONE());
    assert(
        *safe.set_purse(ECONOMY()).unwrap_err().at(0) == 'Ownable: caller is not owner',
        'Access: missions not owner',
    );
    start_cheat_caller_address(missions, OWNER());
    assert(*safe.set_purse(zero()).unwrap_err().at(0) == 'Missions: purse is zero', 'zero');
    safe.set_purse(ECONOMY()).unwrap();
    assert(*safe.set_purse(ANYONE()).unwrap_err().at(0) == 'Missions: purse already set', 'set');
    assert(IMissionsDispatcher { contract_address: missions }.purse() == ECONOMY(), 'purse');
}

/// The constructor's `OwnershipTransferred { previous_owner: 0, new_owner }` (the indexer reads it
/// as the first owner), for every ownable: the spy is set before the deployments.
#[test]
fn test_access_constructor_emits_ownership_transferred() {
    let mut spy = spy_events();
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let ownables = ownables(@systems);
    assert(ownables.len() == 6, 'Access: six ownables');
    for ownable in ownables {
        let event = OwnableComponent::Event::OwnershipTransferred(
            OwnableComponent::OwnershipTransferred { previous_owner: zero(), new_owner: OWNER() },
        );
        spy.assert_emitted(@array![(ownable.contract_address, event)]);
        assert(ownable.owner() == OWNER(), 'Access: constructor owner');
    }
}

/// `accept_ownership` by the zero caller with no proposal passes the pending check (0 == 0): only
/// `set_owner`'s zero check stops it, with `'Ownable: new owner is zero'`. Nothing changes.
#[test]
#[feature("safe_dispatcher")]
fn test_access_accept_ownership_by_zero_without_proposal_reverts() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    for ownable in ownables(@systems) {
        let safe = IOwnableSafeDispatcher { contract_address: ownable.contract_address };
        start_cheat_caller_address(ownable.contract_address, zero());
        let reason = *safe.accept_ownership().unwrap_err().at(0);
        stop_cheat_caller_address(ownable.contract_address);
        assert(reason == 'Ownable: new owner is zero', 'Access: zero accept');
        assert(ownable.owner() == OWNER(), 'Access: owner kept');
        assert(ownable.pending_owner() == zero(), 'Access: no pending');
    }
}

/// The pending owner holds no power until it accepts: its `transfer_ownership` reverts, and the
/// proposal stands.
#[test]
#[feature("safe_dispatcher")]
fn test_access_pending_owner_cannot_transfer() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    for ownable in ownables(@systems) {
        propose(ownable, OWNER(), ANYONE());
        let safe = IOwnableSafeDispatcher { contract_address: ownable.contract_address };
        start_cheat_caller_address(ownable.contract_address, ANYONE());
        let reason = *safe.transfer_ownership(NOONE()).unwrap_err().at(0);
        stop_cheat_caller_address(ownable.contract_address);
        assert(reason == 'Ownable: caller is not owner', 'Access: pending transfers');
        assert(ownable.owner() == OWNER(), 'Access: owner kept');
        assert(ownable.pending_owner() == ANYONE(), 'Access: proposal kept');
    }
}

/// Documented behaviour (the PM's ruling, 2026-10-14, for `set_setup`; #1182 for its successor):
/// `set_missions` is an owner power with no guard. A game bought, then `set_missions` to a
/// `Missions` M2: without Challenge on M2's reporters the game's ending move reverts at the report
/// (`'Quest: not reporter'`) and the game stays in flight; with it, the game ends and is recorded
/// on its own `Economy`, which `Challenge` sets once since #1182 (the economy can no longer be
/// re-pointed under a game in flight).
#[test]
#[feature("safe_dispatcher")]
fn test_set_setup_with_a_game_in_flight_blocks_its_ending() {
    let (store, systems, context) = setup::spawn_game(Mode::Challenge);
    let game_id = context.game_id;
    let challenge = systems.challenge.contract_address;
    // [Setup] M2, crediting the same purse
    let class = declare("Missions").unwrap().contract_class();
    let (m2, _) = class.deploy(@array![OWNER().into()]).unwrap();
    let account = systems.account.contract_address;
    start_cheat_caller_address(m2, OWNER());
    IMissionsDispatcher { contract_address: m2 }.set_purse(account);
    stop_cheat_caller_address(m2);
    start_cheat_caller_address(account, OWNER());
    systems.account.set_reporter(m2, true);
    stop_cheat_caller_address(account);
    // [Owner] re-points Challenge to M2 with the game in flight
    start_cheat_caller_address(challenge, OWNER());
    IChallengeWiringDispatcher { contract_address: challenge }.set_missions(m2);
    start_cheat_caller_address(challenge, PLAYER());
    let safe = IChallengeSafeDispatcher { contract_address: challenge };
    // [M2 has not allowlisted Challenge] the report refuses
    let reason = *safe.surrender(game_id).unwrap_err().at(0);
    assert(reason == 'Quest: not reporter', 'Access: not reporter');
    assert(!store.game(game_id).over, 'Access: game ended');
    // [Allowlisted] the report passes and the game's economy records it
    start_cheat_caller_address(m2, OWNER());
    IMissionsDispatcher { contract_address: m2 }.set_reporter(challenge, true);
    stop_cheat_caller_address(m2);
    safe.surrender(game_id).unwrap();
    assert(store.game(game_id).over, 'Access: game not ended');
    assert(systems.economy.terms(game_id).recorded, 'Access: not recorded');
}

// The class of `Engine` (#1211): set by the constructor and by the owner only, never zero, only a
// class that answers the engine's version; with none (an in-place upgrade before
// `set_engine_class`) every spawn and move of `Challenge` reverts

fn engine_host(challenge: ContractAddress) -> IEngineHostDispatcher {
    IEngineHostDispatcher { contract_address: challenge }
}

#[test]
fn test_access_challenge_engine_class_set_by_the_constructor() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let class = engine_host(systems.challenge.contract_address).engine_class();
    assert(class.into() == setup::engine_class(), 'Access: engine class');
}

#[test]
fn test_access_challenge_engine_class_constructor_refuses_zero() {
    let owner: felt252 = OWNER().into();
    let token: felt252 = ANYONE().into();
    assert(
        constructor_panic(
            "Challenge", array![owner, token, MISSIONS, 0],
        ) == 'Engine: class is zero',
        'Access: engine zero',
    );
}

#[test]
#[should_panic(expected: ('Ownable: caller is not owner',))]
fn test_access_challenge_engine_class_owner_only() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let challenge = systems.challenge.contract_address;
    start_cheat_caller_address(challenge, PLAYER());
    engine_host(challenge).set_engine_class(setup::engine_class().try_into().unwrap());
}

#[test]
#[should_panic(expected: ('Engine: class is zero',))]
fn test_access_challenge_engine_class_never_zero() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let challenge = systems.challenge.contract_address;
    start_cheat_caller_address(challenge, OWNER());
    engine_host(challenge).set_engine_class(0.try_into().unwrap());
}

/// A declared class that is not the engine (no `version`) is refused.
#[test]
#[should_panic]
fn test_access_challenge_engine_class_of_another_class_refused() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let challenge = systems.challenge.contract_address;
    let other = *declare("MockAccount").unwrap().contract_class().class_hash;
    start_cheat_caller_address(challenge, OWNER());
    engine_host(challenge).set_engine_class(other);
}

/// With its slot zero, each entry point that plays fails closed, the game left as it was; the
/// owner's `set_engine_class` lets it play again.
#[test]
#[feature("safe_dispatcher")]
fn test_access_challenge_engine_class_not_set_fails_closed() {
    let (store, systems, context) = setup::spawn_game(Mode::Challenge);
    let game_id = context.game_id;
    let challenge = systems.challenge.contract_address;
    snforge_std::store(challenge, selector!("engine_class"), array![0].span());
    let safe = IChallengeSafeDispatcher { contract_address: challenge };
    start_cheat_caller_address(challenge, PLAYER());
    let none = 'Engine: class not set';
    assert(*safe.spawn(1, ANYONE(), 0).unwrap_err().at(0) == none, 'Access: spawn');
    assert(*safe.spawn_free().unwrap_err().at(0) == none, 'Access: spawn_free');
    let (x, y) = (constants::CENTER + 1, constants::CENTER);
    assert(
        *safe.build(game_id, Orientation::North, x, y).unwrap_err().at(0) == none, 'Access: build',
    );
    assert(*safe.discard(game_id).unwrap_err().at(0) == none, 'Access: discard');
    assert(*safe.surrender(game_id).unwrap_err().at(0) == none, 'Access: surrender');
    assert(!store.game(game_id).over, 'Access: game ended');
    start_cheat_caller_address(challenge, OWNER());
    engine_host(challenge).set_engine_class(setup::engine_class().try_into().unwrap());
    start_cheat_caller_address(challenge, PLAYER());
    safe.surrender(game_id).unwrap();
    assert(store.game(game_id).over, 'Access: game not ended');
}
