//! The ledger of the tests, across the split of `Setup` (#1182, A4): `Missions` wired to its
//! `Account`, deployed together, and a player's account as `Setup` returned it (the cobbles from
//! `Account`, the XP, credits, lifetime counts and claimed achievements from `Missions`), so the
//! tests of `Setup` keep their assertions.

use paved::systems::account::{
    IAccountDispatcher, IAccountDispatcherTrait, IAccountLevelDispatcher,
    IAccountLevelDispatcherTrait,
};
use paved::systems::missions::{
    IMissionsCobblesDispatcher, IMissionsCobblesDispatcherTrait, IMissionsDispatcher,
    IMissionsDispatcherTrait,
};
use paved::tests::setup::setup::OWNER;
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, declare, start_cheat_caller_address,
    stop_cheat_caller_address,
};
use starknet::ContractAddress;

/// A player's account as `Setup` held it in one slot: `Account`'s purse and `Missions`' record.
#[derive(Copy, Drop, Debug, PartialEq, Default)]
pub struct Account {
    pub cobbles: u64,
    pub credits: u16,
    pub games: u16,
    pub forests: u16,
    pub wonders: u16,
    pub big: u16,
    pub high: u16,
    pub achievements_claimed: u64,
    pub xp: u32,
}

fn deploy(name: ByteArray) -> ContractAddress {
    let class = declare(name).unwrap().contract_class();
    let (address, _) = class.deploy(@array![OWNER().into()]).unwrap();
    address
}

/// `Missions` and its `Account`, wired as `scripts/deploy.sh` wires them: `Missions` credits the
/// purse (`set_purse`), a reporter of `Account`; `Account` reads the XP on `Missions`
/// (`set_missions`), a reporter of `Missions` for the XP of PvP. Returns `(missions, account)`.
pub fn deploy_ledger() -> (ContractAddress, ContractAddress) {
    let account = deploy("Account");
    let missions = deploy("Missions");
    wire(missions, account);
    (missions, account)
}

/// Wires `missions` to `account`, as their owner.
pub fn wire(missions: ContractAddress, account: ContractAddress) {
    start_cheat_caller_address(missions, OWNER());
    IMissionsDispatcher { contract_address: missions }.set_purse(account);
    IMissionsDispatcher { contract_address: missions }.set_reporter(account, true);
    stop_cheat_caller_address(missions);
    start_cheat_caller_address(account, OWNER());
    IAccountDispatcher { contract_address: account }.set_reporter(missions, true);
    IAccountDispatcher { contract_address: account }.set_missions(missions);
    stop_cheat_caller_address(account);
}

/// The `Account` that `missions` credits.
pub fn purse_of(missions: ContractAddress) -> ContractAddress {
    IMissionsDispatcher { contract_address: missions }.purse()
}

/// The account of `player_id`, read from `missions` and the `Account` it credits.
pub fn account_of(missions: ContractAddress, player_id: felt252) -> Account {
    let record = IMissionsCobblesDispatcher { contract_address: missions }.record(player_id);
    let purse = IAccountDispatcher { contract_address: purse_of(missions) }.purse(player_id);
    Account {
        cobbles: purse.cobbles,
        credits: record.credits,
        games: record.games,
        forests: record.forests,
        wonders: record.wonders,
        big: record.big,
        high: record.high,
        achievements_claimed: record.achievements_claimed,
        xp: record.xp,
    }
}

/// The level of `player_id`, from the `Account` that `missions` credits.
pub fn level_of_player(missions: ContractAddress, player_id: felt252) -> u16 {
    IAccountLevelDispatcher { contract_address: purse_of(missions) }.player_level(player_id).level
}
