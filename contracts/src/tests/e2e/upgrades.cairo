//! Upgrades (D-17, P-42, P-56, `docs/architecture/upgrades.md`): `Daily`, `Missions`, `Account`,
//! `Economy`, `Collection` and `Vault` (vPAVED) replace their class through OpenZeppelin's
//! `UpgradeableComponent`, gated by the two-step owner; `PavedToken` has no `upgrade` at all. Since
//! D-24 `Daily` runs no `Lobby` class: its `set_lobby_class` is gone (`e2e/cold_paths_audit.cairo`
//! pins the dead `lobby_class` slot).

use core::num::traits::Zero;
use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
use openzeppelin_interfaces::erc4626::{ERC4626ABIDispatcher, ERC4626ABIDispatcherTrait};
use openzeppelin_interfaces::upgrades::{
    IUpgradeableDispatcher, IUpgradeableDispatcherTrait, IUpgradeableSafeDispatcher,
    IUpgradeableSafeDispatcherTrait,
};
use openzeppelin_interfaces::votes::{IVotesDispatcher, IVotesDispatcherTrait};
use openzeppelin_upgrades::UpgradeableComponent;
use paved::components::ownable::{IOwnableDispatcher, IOwnableDispatcherTrait};
use paved::level::curve::XP_ATTACK;
use paved::ports::herald::{IHeraldDispatcher, IHeraldDispatcherTrait, OutcomeTrait};
use paved::ports::spoils::{ISpoilsDispatcher, ISpoilsDispatcherTrait, Spoils, SpoilsTrait};
use paved::systems::account::{
    ChestsPacking, IAccountChestsDispatcher, IAccountChestsDispatcherTrait, IAccountDispatcher,
    IAccountDispatcherTrait, IAccountPacksDispatcher, IAccountPacksDispatcherTrait, PackPacking,
    PursePacking,
};
use paved::systems::avatar::{IAvatarSkinsDispatcher, IAvatarSkinsDispatcherTrait};
use paved::systems::economy::IEconomyDispatcherTrait;
use paved::systems::missions::{
    AchievementCobblesPacking, DAILY, DAY, IMissionsCobblesDispatcher,
    IMissionsCobblesDispatcherTrait, IMissionsDispatcher, IMissionsDispatcherTrait,
    IMissionsLeagueDispatcher, IMissionsLeagueDispatcherTrait, ProgressPacking, PvpProgressPacking,
    QuestCobblesPacking, RecordPacking, WEEKLY, WEEK_START,
};
use paved::systems::vault::{IVaultDispatcher, IVaultDispatcherTrait};
use paved::tests::e2e::cobbles_ledger::{REPORTER, fresh_setup, paid_report};
use paved::tests::ledger::purse_of;
use paved::tests::setup::setup;
use paved::tests::setup::setup::{ANYONE, OWNER, PLAYER};
use paved::types::mode::Mode;
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait, declare, load,
    map_entry_address, spy_events, start_cheat_caller_address, stop_cheat_caller_address,
};
use starknet::{ClassHash, ContractAddress};

/// The class a contract is upgraded to: it reads any storage slot of the contract, so that a value
/// stored before the upgrade is read back through the new class.
#[starknet::interface]
pub trait IUpgradeProbe<TContractState> {
    fn probe(self: @TContractState, address: felt252) -> felt252;
}

#[starknet::contract]
pub mod UpgradeProbe {
    use starknet::SyscallResultTrait;
    use starknet::storage_access::{storage_address_from_base, storage_base_address_from_felt252};

    #[storage]
    struct Storage {}

    #[abi(embed_v0)]
    impl UpgradeProbeImpl of super::IUpgradeProbe<ContractState> {
        fn probe(self: @ContractState, address: felt252) -> felt252 {
            let base = storage_base_address_from_felt252(address);
            starknet::syscalls::storage_read_syscall(0, storage_address_from_base(base))
                .unwrap_syscall()
        }
    }
}

/// One PAVED (and one vPAVED) in base units.
const ONE: u256 = 1_000_000_000_000_000_000;

fn class_of(name: ByteArray) -> ClassHash {
    *declare(name).unwrap().contract_class().class_hash
}

/// The raw slot of a plain storage variable.
fn raw(contract: ContractAddress, name: felt252) -> felt252 {
    *load(contract, name, 1).at(0)
}

/// Every upgradable contract, with one storage variable its constructor or the setup wrote: its
/// name (the slot) and its value.
fn upgradables(systems: @setup::Systems) -> Array<(ContractAddress, felt252, felt252)> {
    let challenge: felt252 = (*systems.challenge.contract_address).into();
    array![
        (
            *systems.challenge.contract_address,
            selector!("missions"),
            (*systems.missions.contract_address).into(),
        ),
        (
            *systems.account.contract_address,
            selector!("economy"),
            (*systems.economy.contract_address).into(),
        ),
        (
            *systems.missions.contract_address,
            map_entry_address(selector!("Quest_reporters"), array![challenge].span()),
            1,
        ),
        (*systems.economy.contract_address, selector!("game"), challenge),
        (*systems.collection.contract_address, selector!("daily"), challenge),
        ((*systems.economy).addresses().vault, selector!("exit_fee"), 500),
    ]
}

// Upgrade

#[test]
#[available_gas(l2_gas: 79480367)]
#[feature("safe_dispatcher")]
fn test_upgrade_reverts_for_non_owner() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let probe = class_of("UpgradeProbe");
    for (contract, _, _) in upgradables(@systems) {
        let upgradeable = IUpgradeableSafeDispatcher { contract_address: contract };
        // A stranger, then the pending owner before it accepts
        start_cheat_caller_address(contract, ANYONE());
        let error = upgradeable.upgrade(probe).unwrap_err();
        assert(*error.at(0) == 'Ownable: caller is not owner', 'Upgrade: stranger');
        start_cheat_caller_address(contract, OWNER());
        IOwnableDispatcher { contract_address: contract }.transfer_ownership(ANYONE());
        start_cheat_caller_address(contract, ANYONE());
        let error = upgradeable.upgrade(probe).unwrap_err();
        assert(*error.at(0) == 'Ownable: caller is not owner', 'Upgrade: pending owner');
        stop_cheat_caller_address(contract);
    }
}

#[test]
#[available_gas(l2_gas: 70306365)]
#[feature("safe_dispatcher")]
fn test_upgrade_reverts_on_zero_class_hash() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    for (contract, _, _) in upgradables(@systems) {
        start_cheat_caller_address(contract, OWNER());
        let error = IUpgradeableSafeDispatcher { contract_address: contract }
            .upgrade(Zero::zero())
            .unwrap_err();
        assert(*error.at(0) == 'Class hash cannot be zero', 'Upgrade: zero class');
        stop_cheat_caller_address(contract);
    }
}

/// The owner replaces the class: OpenZeppelin's `Upgraded` is emitted, and the value stored before
/// is read back through the new class.
#[test]
#[available_gas(l2_gas: 73065089)]
fn test_upgrade_by_owner_emits_and_keeps_the_state() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let probe = class_of("UpgradeProbe");
    for (contract, slot, value) in upgradables(@systems) {
        assert(value != 0, 'Upgrade: value set');
        let mut spy = spy_events();
        start_cheat_caller_address(contract, OWNER());
        IUpgradeableDispatcher { contract_address: contract }.upgrade(probe);
        stop_cheat_caller_address(contract);
        let event = UpgradeableComponent::Event::Upgraded(
            UpgradeableComponent::Upgraded { class_hash: probe },
        );
        spy.assert_emitted(@array![(contract, event)]);
        let probed = IUpgradeProbeDispatcher { contract_address: contract };
        assert(probed.probe(slot) == value, 'Upgrade: state kept');
        assert(probed.probe(selector!("owner")) == OWNER().into(), 'Upgrade: owner kept');
    }
}

/// After a two-step transfer, the new owner upgrades and the old one no longer can.
#[test]
#[available_gas(l2_gas: 81981753)]
#[feature("safe_dispatcher")]
fn test_upgrade_follows_the_ownership_transfer() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let probe = class_of("UpgradeProbe");
    for (contract, _, _) in upgradables(@systems) {
        let ownable = IOwnableDispatcher { contract_address: contract };
        start_cheat_caller_address(contract, OWNER());
        ownable.transfer_ownership(ANYONE());
        start_cheat_caller_address(contract, ANYONE());
        ownable.accept_ownership();
        start_cheat_caller_address(contract, OWNER());
        let error = IUpgradeableSafeDispatcher { contract_address: contract }
            .upgrade(probe)
            .unwrap_err();
        assert(*error.at(0) == 'Ownable: caller is not owner', 'Upgrade: old owner');
        start_cheat_caller_address(contract, ANYONE());
        IUpgradeableDispatcher { contract_address: contract }.upgrade(probe);
        stop_cheat_caller_address(contract);
        let probed = IUpgradeProbeDispatcher { contract_address: contract };
        assert(probed.probe(selector!("owner")) == ANYONE().into(), 'Upgrade: new owner');
    }
}

// Not upgradable: PavedToken

/// `PavedToken` has no `upgrade` entry point: a call to its selector finds none.
#[test]
#[available_gas(l2_gas: 66356235)]
#[feature("safe_dispatcher")]
fn test_paved_token_has_no_upgrade() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let contract = systems.economy.addresses().paved;
    start_cheat_caller_address(contract, OWNER());
    let error = IUpgradeableSafeDispatcher { contract_address: contract }
        .upgrade(class_of("UpgradeProbe"))
        .unwrap_err();
    assert(*error.at(0) == 'ENTRYPOINT_NOT_FOUND', 'Upgrade: entry point found');
    stop_cheat_caller_address(contract);
}

// The Vault (vPAVED, P-56, D-31): its upgrade keeps the shares, the PAVED behind them, the USDC
// reward and the votes

/// After a paid game (its margin paid to the Vault in USDC, D-31) and the owner's self-delegation,
/// the owner upgrades the Vault: the new class reads the same shares, supply, fee, votes and reward
/// (its token, its index, its total paid), and the PAVED and the USDC it holds, which the tokens
/// hold, have not moved: the rate is kept.
#[test]
fn test_upgrade_of_the_vault_keeps_the_shares_the_rate_and_the_votes() {
    let (_, systems, _) = setup::spawn_game(Mode::Challenge);
    let addresses = systems.economy.addresses();
    let vault = addresses.vault;
    let paved = IERC20Dispatcher { contract_address: addresses.paved };
    let usdc = IERC20Dispatcher { contract_address: addresses.usdc };
    let share = ERC4626ABIDispatcher { contract_address: vault };
    let reward = IVaultDispatcher { contract_address: vault };
    start_cheat_caller_address(vault, OWNER());
    IVotesDispatcher { contract_address: vault }.delegate(OWNER());
    stop_cheat_caller_address(vault);
    let balance = share.balance_of(OWNER());
    let supply = share.total_supply();
    let assets = paved.balance_of(vault);
    let rate = share.convert_to_assets(ONE);
    // The stake-1 game's margin (2 USDC less its burn quote, 73.68 % of it) is in the Vault as
    // USDC; its PAVED is the owner's deposit alone
    assert(assets == supply, 'Vault: no PAVED in');
    let paid = reward.total_paid();
    let index = reward.reward_index();
    assert(paid == 526_400, 'Vault: margin paid');
    assert(usdc.balance_of(vault) == paid, 'Vault: margin in');
    start_cheat_caller_address(vault, OWNER());
    IUpgradeableDispatcher { contract_address: vault }.upgrade(class_of("UpgradeProbe"));
    stop_cheat_caller_address(vault);
    let probed = IUpgradeProbeDispatcher { contract_address: vault };
    let owner: felt252 = OWNER().into();
    let key = map_entry_address(selector!("ERC20_balances"), array![owner].span());
    assert(probed.probe(key) == balance.low.into(), 'Vault: balance kept');
    assert(
        probed.probe(selector!("ERC20_total_supply")) == supply.low.into(), 'Vault: supply kept',
    );
    assert(probed.probe(selector!("exit_fee")) == 500, 'Vault: fee kept');
    assert(probed.probe(selector!("owner")) == owner, 'Vault: owner kept');
    let delegate = map_entry_address(selector!("Votes_delegatee"), array![owner].span());
    assert(probed.probe(delegate) == owner, 'Vault: delegation kept');
    // The reward, appended after the fee (D-31, P-42)
    assert(probed.probe(selector!("usdc")) == addresses.usdc.into(), 'Vault: reward token kept');
    assert(probed.probe(selector!("reward_index")) == index.low.into(), 'Vault: index kept');
    assert(probed.probe(selector!("total_paid")) == paid.low.into(), 'Vault: total paid kept');
    // The PAVED behind the shares and the USDC to claim are the tokens': the rate the next class
    // computes is the same
    assert(paved.balance_of(vault) == assets, 'Vault: assets kept');
    assert(usdc.balance_of(vault) == paid, 'Vault: USDC kept');
    assert(ONE * (assets + 1) / (supply + 1) == rate, 'Vault: rate kept');
}

// Storage layout: the key variables of the wiring and of `Economy`, pinned by name

/// The raw slot of a map entry.
fn raw_entry(contract: ContractAddress, map: felt252, key: Array<felt252>) -> felt252 {
    *load(contract, map_entry_address(map, key.span()), 1).at(0)
}

/// The Vault's layout (P-42 since P-56): its components' variables, its fee and its USDC reward
/// (D-31, appended after the fee), read at the raw address of their names after a paid spawn and a
/// delegation. A rename or a retype of a substorage field fails here.
#[test]
fn test_upgrade_layout_pins_the_vault_by_name() {
    let (_, systems, _) = setup::spawn_game(Mode::Challenge);
    let addresses = systems.economy.addresses();
    let vault = addresses.vault;
    let owner: felt252 = OWNER().into();
    start_cheat_caller_address(vault, OWNER());
    IVotesDispatcher { contract_address: vault }.delegate(OWNER());
    IOwnableDispatcher { contract_address: vault }.transfer_ownership(ANYONE());
    stop_cheat_caller_address(vault);
    let share = ERC4626ABIDispatcher { contract_address: vault };
    // [Ownable] flat, as in every owned contract
    assert(raw(vault, selector!("owner")) == owner, 'Pin: vault owner');
    assert(raw(vault, selector!("pending_owner")) == ANYONE().into(), 'Pin: vault pending');
    // [ERC20] the share
    assert(
        raw(vault, selector!("ERC20_total_supply")) == share.total_supply().low.into(),
        'Pin: vault supply',
    );
    assert(
        raw_entry(vault, selector!("ERC20_balances"), array![owner]) == share
            .balance_of(OWNER())
            .low
            .into(),
        'Pin: vault balances',
    );
    // [ERC4626] the asset, [Votes] the delegation (its checkpoints are a `Vec`, whose length lives
    // at a derived address, not at the name), the fee
    assert(raw(vault, selector!("ERC4626_asset")) == addresses.paved.into(), 'Pin: vault asset');
    assert(
        raw_entry(vault, selector!("Votes_delegatee"), array![owner]) == owner,
        'Pin: vault delegatee',
    );
    assert(raw(vault, selector!("exit_fee")) == 500, 'Pin: vault exit_fee');
    // [Reward] the token, the index and the total paid, after the paid spawn's margin
    let reward = IVaultDispatcher { contract_address: vault };
    assert(reward.total_paid() != 0, 'Pin: vault paid nothing');
    assert(raw(vault, selector!("usdc")) == addresses.usdc.into(), 'Pin: vault usdc');
    assert(
        raw(vault, selector!("reward_index")) == reward.reward_index().low.into(),
        'Pin: vault reward_index',
    );
    assert(
        raw(vault, selector!("total_paid")) == reward.total_paid().low.into(),
        'Pin: vault total_paid',
    );
}

/// An upgrade keeps the storage only if the new class finds every variable at its slot, and the
/// slot is the name (`docs/architecture/upgrades.md`). These are the wiring of `Challenge` (held by
/// `Setup` from D-25 E to #1182), of `Missions` and `Account` with their ownables, and the
/// variables of `Economy` that hold its wiring and its money terms, read at the raw address of
/// their name after a paid spawn. A rename or a retype fails here; whoever adds one adds it here.
#[test]
fn test_upgrade_layout_pins_setup_and_economy_by_name() {
    let (_, systems, context) = setup::spawn_game(Mode::Challenge);
    let wiring = systems.challenge.contract_address;
    let missions = systems.missions.contract_address;
    let account = systems.account.contract_address;
    let economy = systems.economy.contract_address;
    let addresses = systems.economy.addresses();
    let (pool_key, _) = systems.economy.pool();

    // [Challenge] its wiring: `Missions`, the two addresses set once
    assert(raw(wiring, selector!("missions")) == missions.into(), 'Pin: challenge missions');
    assert(raw(wiring, selector!("economy")) == economy.into(), 'Pin: challenge economy');
    assert(
        raw(wiring, selector!("collection")) == systems.collection.contract_address.into(),
        'Pin: challenge collection',
    );
    // [Missions] the ownable, the purse
    start_cheat_caller_address(missions, OWNER());
    IOwnableDispatcher { contract_address: missions }.transfer_ownership(ANYONE());
    stop_cheat_caller_address(missions);
    assert(raw(missions, selector!("owner")) == OWNER().into(), 'Pin: missions owner');
    assert(raw(missions, selector!("pending_owner")) == ANYONE().into(), 'Pin: missions pending');
    assert(raw(missions, selector!("purse")) == account.into(), 'Pin: missions purse');
    // [Account] the ownable, the economy of the packs
    assert(raw(account, selector!("owner")) == OWNER().into(), 'Pin: account owner');
    assert(raw(account, selector!("economy")) == economy.into(), 'Pin: account economy');

    // [Economy] the ownable, the addresses, the pool, the packed records, the purchase's maps
    assert(raw(economy, selector!("owner")) == OWNER().into(), 'Pin: economy owner');
    assert(raw(economy, selector!("pending_owner")) == 0, 'Pin: economy pending');
    assert(raw(economy, selector!("game")) == addresses.game.into(), 'Pin: economy game');
    assert(raw(economy, selector!("paved")) == addresses.paved.into(), 'Pin: economy paved');
    assert(raw(economy, selector!("usdc")) == addresses.usdc.into(), 'Pin: economy usdc');
    assert(raw(economy, selector!("vault")) == addresses.vault.into(), 'Pin: economy vault');
    assert(raw(economy, selector!("router")) == addresses.router.into(), 'Pin: economy router');
    assert(raw(economy, selector!("pool_fee")) == pool_key.fee.into(), 'Pin: economy pool_fee');
    assert(
        raw(economy, selector!("tick_spacing")) == pool_key.tick_spacing.into(),
        'Pin: economy tick_spacing',
    );
    assert(raw(economy, selector!("config")) != 0, 'Pin: economy config');
    assert(raw(economy, selector!("ema")) != 0, 'Pin: economy ema');
    assert(raw(economy, selector!("guard")) != 0, 'Pin: economy guard');
    let game: felt252 = context.game_id.into();
    assert(
        raw_entry(economy, selector!("players"), array![game]) == PLAYER().into(),
        'Pin: economy players',
    );
    assert(raw_entry(economy, selector!("terms"), array![game]) != 0, 'Pin: economy terms');
}

/// The members of the components of `Missions`, `Account` and `Avatar` (#1181 moved them into
/// `PurseComponent`, `PackComponent`, `SkinComponent` and `MissionsComponent`; #1182 split them
/// across the three contracts, all `#[substorage(v0)]`), read at the raw address of their names
/// after a write through the entry points: a rename, a retype or a non-flat substorage fails here.
/// Each packed record is compared with its view, packed.
#[test]
fn test_upgrade_layout_pins_setup_components_by_name() {
    // [Setup] `Missions` and its `Account` with the fresh quests and achievements and their
    // cobbles, and an `Avatar` spending on that `Account`
    let setup = fresh_setup();
    let account = purse_of(setup);
    let class = declare("Avatar").unwrap().contract_class();
    let (avatar, _) = class.deploy(@array![OWNER().into(), account.into()]).unwrap();
    let player: felt252 = PLAYER().into();
    let time = WEEK_START + DAY;
    let day = time / DAY;
    // A paid game over (the day, the week, the record), the PvP and league tallies, cobbles
    paid_report(setup, PLAYER(), time, 1, 10, 1);
    start_cheat_caller_address(setup, REPORTER());
    let league = IMissionsLeagueDispatcher { contract_address: setup };
    IHeraldDispatcher { contract_address: setup }
        .report_outcome(player, OutcomeTrait::attack(3).pack(), 0);
    league.report_league(player, 1);
    stop_cheat_caller_address(setup);
    // An attack's spoils on `Account` (`Missions` its reporter): 100 cobbles and a basic chest
    start_cheat_caller_address(account, setup);
    let spoils = Spoils {
        chest: 1, source: XP_ATTACK, league: 4, cobbles: 100, ..Default::default(),
    };
    ISpoilsDispatcher { contract_address: account }.grant(player, spoils.pack());
    stop_cheat_caller_address(account);
    // The owner's settings: the spenders, a pack, a skin's price
    let admin = IAccountDispatcher { contract_address: account };
    let packs = IAccountPacksDispatcher { contract_address: account };
    let skins = IAvatarSkinsDispatcher { contract_address: avatar };
    start_cheat_caller_address(account, OWNER());
    IAccountChestsDispatcher { contract_address: account }.set_vrf_provider(ANYONE());
    admin.set_spender(ANYONE(), true);
    admin.set_spender(avatar, true);
    packs.set_pack(1, 100, 1_000_000, true);
    stop_cheat_caller_address(account);
    start_cheat_caller_address(avatar, OWNER());
    skins.set_skin_price(1, 1, 50);
    stop_cheat_caller_address(avatar);
    // The player's tutorial, skin and active skins
    start_cheat_caller_address(setup, PLAYER());
    IMissionsDispatcher { contract_address: setup }.claim_tutorial();
    stop_cheat_caller_address(setup);
    start_cheat_caller_address(avatar, PLAYER());
    skins.buy_skin(1, 1);
    skins.set_skins(array![(1, 1)].span());
    stop_cheat_caller_address(avatar);

    // [Purse] the account slot, the spenders, the reporters (`Account`)
    let purse = PursePacking::pack(admin.purse(player));
    assert(purse != 0, 'Pin: purse written');
    assert(raw_entry(account, selector!("accounts"), array![player]) == purse, 'Pin: accounts');
    assert(
        raw_entry(account, selector!("spenders"), array![ANYONE().into()]) == 1, 'Pin: spenders',
    );
    assert(raw_entry(account, selector!("reporters"), array![setup.into()]) == 1, 'Pin: reporters');
    // [Pack] the packs (`Account`)
    assert(
        raw_entry(account, selector!("packs"), array![1]) == PackPacking::pack(packs.pack(1)),
        'Pin: packs',
    );
    // [Chest] the chests, the VRF provider (`Account`, #1187)
    let chests = ChestsPacking::pack(
        IAccountChestsDispatcher { contract_address: account }.chests(player),
    );
    assert(chests != 0, 'Pin: chests written');
    assert(raw_entry(account, selector!("chests"), array![player]) == chests, 'Pin: chests');
    assert(raw(account, selector!("vrf_provider")) == ANYONE().into(), 'Pin: vrf_provider');
    // [Skin] the prices, the owned skins, the active skins (`Avatar`)
    assert(raw_entry(avatar, selector!("skin_prices"), array![1, 1]) == 50, 'Pin: skin_prices');
    assert(raw_entry(avatar, selector!("skins"), array![player, 1]) == 0x2, 'Pin: skins');
    assert(raw_entry(avatar, selector!("active_skins"), array![player]) == 1, 'Pin: active_skins');
    // [Missions] the record, the tutorial, the days and weeks, the cobbles of the quests and
    // achievements, the PvP days and weeks, the league groups (`Missions`)
    let cobbles = IMissionsCobblesDispatcher { contract_address: setup };
    let record = RecordPacking::pack(cobbles.record(player));
    assert(record != 0, 'Pin: record written');
    assert(raw_entry(setup, selector!("records"), array![player]) == record, 'Pin: records');
    assert(
        raw_entry(setup, selector!("tutorial_claims"), array![player]) == 1, 'Pin: tutorial_claims',
    );
    let day_word = ProgressPacking::pack(cobbles.day_progress(player, day));
    assert(day_word != 0, 'Pin: day written');
    assert(
        raw_entry(setup, selector!("days"), array![player, day.into()]) == day_word, 'Pin: days',
    );
    let week_word = ProgressPacking::pack(cobbles.week_progress(player, 0));
    assert(week_word != 0, 'Pin: week written');
    assert(raw_entry(setup, selector!("weeks"), array![player, 0]) == week_word, 'Pin: weeks');
    let quest = QuestCobblesPacking::pack(cobbles.quest_cobbles(1));
    assert(quest != 0, 'Pin: quest cobbles written');
    assert(raw_entry(setup, selector!("quest_cobbles"), array![1]) == quest, 'Pin: quest_cobbles');
    assert(
        raw_entry(setup, selector!("quest_lists"), array![DAILY.into()]) != 0, 'Pin: quest_lists',
    );
    let achievement = AchievementCobblesPacking::pack(cobbles.achievement_cobbles(1));
    assert(achievement != 0, 'Pin: achievement cobbles');
    assert(
        raw_entry(setup, selector!("achievement_cobbles"), array![1]) == achievement,
        'Pin: achievement_cobbles',
    );
    let pvp_day = PvpProgressPacking::pack(league.pvp_progress(player, DAILY, day));
    assert(pvp_day != 0, 'Pin: pvp day written');
    assert(
        raw_entry(setup, selector!("pvp_days"), array![player, day.into()]) == pvp_day,
        'Pin: pvp_days',
    );
    let pvp_week = PvpProgressPacking::pack(league.pvp_progress(player, WEEKLY, 0));
    assert(
        raw_entry(setup, selector!("pvp_weeks"), array![player, 0]) == pvp_week, 'Pin: pvp_weeks',
    );
    assert(raw_entry(setup, selector!("league_groups"), array![player]) == 1, 'Pin: league_groups');
    assert(raw(setup, selector!("purse")) == account.into(), 'Pin: purse');
}
