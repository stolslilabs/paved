//! A fresh deployment of the whole Contracts v2 set (#1200, D1), as `scripts/deploy.sh` makes it:
//! every contract of `contracts/deployments/set/wiring.json` deployed in its order (the economy's
//! left out without it), then every row of the table read back and set where it is missing, then
//! read back again, then the schedules of `schedules.json`, then the PvP quests of `quests.json`
//! (defined and listed, the script's definitions step). Nothing is wired by hand here: a row
//! missing from the table is missing from this deployment too, and the loop fails on it.

use core::num::traits::Zero;
use openzeppelin_interfaces::erc4626::{IERC4626Dispatcher, IERC4626DispatcherTrait};
use paved::mocks::router::{IMockRouterDispatcher, IMockRouterDispatcherTrait};
use paved::schedule::clock::{FIRST_MONDAY_S, WEEK_S};
use paved::systems::economy::decided;
use paved::systems::faucet::{IFaucetDispatcher, IFaucetDispatcherTrait};
use paved::systems::missions::{
    IMissionsCobblesDispatcher, IMissionsCobblesDispatcherTrait, IMissionsDispatcher,
    IMissionsDispatcherTrait, IMissionsMilestonesDispatcher, IMissionsMilestonesDispatcherTrait,
};
use paved::systems::vault::DEFAULT_EXIT_FEE_BPS;
use paved::tests::setup::setup::{
    IERC20DispatcherTrait, LAUNCH_RATE, MEAN0, OWNER, PAVED, USDC, deploy, engine_class, next_tx,
};
use quiver_quest::types::schedule::QuestSchedule;
use quiver_quest::types::task::QuestTask;
use snforge_std::{start_cheat_caller_address, stop_cheat_caller_address};
use starknet::ContractAddress;
use starknet::syscalls::call_contract_syscall;
use super::wiring::{
    ACCOUNT, ARENA, Arg, CHALLENGE, COLLECTION, COLOSSUS, CONTRACT_COUNT, ECONOMY, FAUCET,
    GROUP_CORE, GROUP_ECONOMY, GROUP_NO_ECONOMY, GUILD, MASTERPIECE, MATCHMAKER, MISSIONS,
    MOCK_ROUTER, PAVED_TOKEN, Row, STORY, TOURNAMENT, TRIAL, VAULT, VILLAGE, VOYAGE, VRF_PROVIDER,
    economy_contracts, quests, rows, schedules,
};

/// The deployed set: one address per contract of the table (zero when left out), then the VRF
/// provider, at the table's indices.
#[derive(Drop, Clone)]
pub struct Deployment {
    pub addresses: Array<ContractAddress>,
    pub economy: bool,
}

#[generate_trait]
pub impl DeploymentImpl of DeploymentTrait {
    fn at(self: @Deployment, index: u8) -> ContractAddress {
        *self.addresses.at(index.into())
    }

    fn arg(self: @Deployment, arg: Arg) -> felt252 {
        match arg {
            Arg::Contract(index) => self.at(index).into(),
            Arg::Value(value) => value,
        }
    }

    fn args(self: @Deployment, args: Span<Arg>) -> Array<felt252> {
        let mut out = array![];
        for arg in args {
            out.append(self.arg(*arg));
        }
        out
    }

    /// Whether a row belongs to this deployment.
    fn holds(self: @Deployment, row: @Row) -> bool {
        let group = *row.group;
        group == GROUP_CORE
            || (group == GROUP_ECONOMY && *self.economy)
            || (group == GROUP_NO_ECONOMY && !*self.economy)
    }

    /// Whether `row` reads back as the table says.
    fn wired(self: @Deployment, row: @Row) -> bool {
        let answer = call_contract_syscall(
            self.at(*row.contract), *row.get, self.args(*row.get_args).span(),
        )
            .unwrap();
        let mut ok = true;
        let mut i = *row.at;
        for expect in row.expect {
            if *answer.at(i) != self.arg(*expect) {
                ok = false;
            }
            i += 1;
        }
        ok
    }
}

/// Deploys the set (with the economy or without it), wires it from the table and sets the
/// schedules; every contract owned by `OWNER`.
pub fn deploy_set(economy: bool) -> Deployment {
    let owner: felt252 = OWNER().into();
    let engine = engine_class();
    let skip = economy_contracts();
    // [Setup] The VRF mock first: Matchmaker's and Arena's constructors take it
    let provider = deploy("MockVrfProvider", array![]);
    let mut addresses: Array<ContractAddress> = array![];
    let mut i: u8 = 0;
    while i != CONTRACT_COUNT {
        let address = if *skip.at(i.into()) && !economy {
            Zero::zero()
        } else {
            deploy_one(i, owner, engine, provider.into(), @addresses)
        };
        addresses.append(address);
        i += 1;
    }
    addresses.append(provider);
    assert(addresses.len() == VRF_PROVIDER.into() + 1, 'deploy: count');
    let deployment = Deployment { addresses, economy };
    wire(@deployment);
    if economy {
        // [Setup] Challenge's provider is the deploy script's own step (`fresh_vrf_step`)
        let challenge = deployment.at(CHALLENGE);
        start_cheat_caller_address(challenge, OWNER());
        call_contract_syscall(
            challenge, selector!("set_vrf_provider"), array![provider.into()].span(),
        )
            .unwrap();
        stop_cheat_caller_address(challenge);
    }
    set_schedules(@deployment);
    define_quests(@deployment);
    next_tx();
    deployment
}

/// The PvP quests of `quests.json`, defined and listed by Missions' owner, then read back
/// (`quest_cobbles`), as the script's definitions step sends them.
fn define_quests(deployment: @Deployment) {
    let missions = deployment.at(MISSIONS);
    let admin = IMissionsDispatcher { contract_address: missions };
    let milestones = IMissionsMilestonesDispatcher { contract_address: missions };
    start_cheat_caller_address(missions, OWNER());
    for quest in quests() {
        let schedule = QuestSchedule {
            start: quest.start, end: 0, duration: quest.duration, interval: quest.interval,
        };
        let task = QuestTask { task_id: quest.task, total: quest.total };
        admin.define_quest(quest.id, schedule, array![task].span(), array![].span());
        milestones.list_quest(quest.id);
        let listed = IMissionsCobblesDispatcher { contract_address: missions }
            .quest_cobbles(quest.id);
        assert(
            listed.task == quest.task && listed.total == quest.total, 'deploy: quest not listed',
        );
    }
    // With the economy, the Challenge's Daily Run as the script defines it (`FRESH_QUESTS`' first
    // row: a paid game a day) and its 5 Cobbles (`FRESH_QUEST_COBBLES`): the quest the loop claims
    if *deployment.economy {
        let schedule = QuestSchedule { start: 0, end: 0, duration: 86_400, interval: 86_400 };
        let task = QuestTask { task_id: 1, total: 1 };
        admin.define_quest(1, schedule, array![task].span(), array![].span());
        IMissionsCobblesDispatcher { contract_address: missions }.set_quest_cobbles(1, 5);
    }
    stop_cheat_caller_address(missions);
}

/// Sets each row of the table this deployment holds where it is missing, as the owner, then
/// reads every one back.
pub fn wire(deployment: @Deployment) {
    let table = rows();
    for row in table.span() {
        if !deployment.holds(row) || deployment.wired(row) {
            continue;
        }
        let target = deployment.at(*row.contract);
        start_cheat_caller_address(target, OWNER());
        call_contract_syscall(target, *row.set, deployment.args(*row.args).span()).unwrap();
        stop_cheat_caller_address(target);
    }
    for row in table.span() {
        if deployment.holds(row) {
            assert(deployment.wired(row), 'deploy: a row is not wired');
        }
    }
}

/// The schedules of `schedules.json` on their holders: from the next period of the default
/// calendar (weekly from `FIRST_MONDAY_S`), at its first second, as the script derives them.
fn set_schedules(deployment: @Deployment) {
    let now = starknet::get_block_timestamp();
    let since: u32 = if now < FIRST_MONDAY_S {
        1
    } else {
        ((now - FIRST_MONDAY_S) / WEEK_S.into() + 1).try_into().unwrap()
    };
    let origin: u64 = FIRST_MONDAY_S + since.into() * WEEK_S.into();
    for schedule in schedules() {
        let holder = deployment.at(schedule.holder);
        if holder.is_zero() {
            continue;
        }
        let mut calldata: Array<felt252> = array![
            schedule.kind.into(), origin.into(), since.into(),
        ];
        for field in schedule.fields {
            calldata.append(*field);
        }
        start_cheat_caller_address(holder, OWNER());
        call_contract_syscall(holder, selector!("set_schedule"), calldata.span()).unwrap();
        stop_cheat_caller_address(holder);
        let word = call_contract_syscall(
            holder, selector!("schedule"), array![schedule.kind.into()].span(),
        )
            .unwrap();
        assert(*word.at(0) != 0, 'deploy: schedule not set');
    }
}

/// Deploys the contract of index `i` with its constructor's arguments, as `scripts/deploy.sh`
/// passes them.
fn deploy_one(
    i: u8, owner: felt252, engine: felt252, provider: felt252, deployed: @Array<ContractAddress>,
) -> ContractAddress {
    let at = |index: u8| -> felt252 {
        (*deployed.at(index.into())).into()
    };
    if i == FAUCET {
        deploy("Faucet", array![])
    } else if i == PAVED_TOKEN {
        deploy("PavedToken", array![owner, owner])
    } else if i == MOCK_ROUTER {
        deploy("MockRouter", array![at(PAVED_TOKEN), at(FAUCET)])
    } else if i == VAULT {
        deploy("Vault", array![owner, at(PAVED_TOKEN), at(FAUCET), DEFAULT_EXIT_FEE_BPS.into()])
    } else if i == ECONOMY {
        deploy_economy(deployed)
    } else if i == ACCOUNT {
        deploy("Account", array![owner])
    } else if i == MISSIONS {
        deploy("Missions", array![owner])
    } else if i == CHALLENGE {
        deploy("Challenge", array![owner, at(FAUCET), at(MISSIONS), engine])
    } else if i == COLLECTION {
        deploy("Collection", array![owner])
    } else if i == STORY {
        deploy("Story", array![owner, at(ACCOUNT), engine])
    } else if i == super::wiring::AVATAR {
        deploy("Avatar", array![owner, at(ACCOUNT)])
    } else if i == MATCHMAKER {
        deploy("Matchmaker", array![owner, at(MISSIONS), at(ACCOUNT), provider])
    } else if i == VILLAGE {
        deploy("Village", array![owner, at(ACCOUNT), engine])
    } else if i == ARENA {
        deploy("Arena", array![owner, at(MATCHMAKER), at(VILLAGE), at(STORY), provider, engine])
    } else if i == TRIAL {
        deploy("Trial", array![owner, engine])
    } else if i == TOURNAMENT {
        deploy("Tournament", array![owner])
    } else if i == GUILD {
        deploy("Guild", array![owner])
    } else if i == VOYAGE {
        deploy("Voyage", array![owner, engine])
    } else if i == MASTERPIECE {
        deploy("Masterpiece", array![owner, engine])
    } else {
        assert(i == COLOSSUS, 'deploy: unknown contract');
        deploy("Colossus", array![owner])
    }
}

/// `Economy` as the script deploys it: the pool seeded with 800,000 PAVED and 10,000 USDC, the
/// owner's 200,000 PAVED staked in the Vault, the decided configuration and the launch rate.
fn deploy_economy(deployed: @Array<ContractAddress>) -> ContractAddress {
    let owner = OWNER();
    let paved = *deployed.at(PAVED_TOKEN.into());
    let usdc = *deployed.at(FAUCET.into());
    let router = *deployed.at(MOCK_ROUTER.into());
    let vault = *deployed.at(VAULT.into());
    IFaucetDispatcher { contract_address: usdc }.mint(owner, 10_000 * USDC);
    let paved_token = paved::mocks::token::IERC20Dispatcher { contract_address: paved };
    start_cheat_caller_address(paved, owner);
    paved_token.approve(router, 800_000 * PAVED);
    paved_token.approve(vault, 200_000 * PAVED);
    stop_cheat_caller_address(paved);
    start_cheat_caller_address(usdc, owner);
    paved::mocks::token::IERC20Dispatcher { contract_address: usdc }.approve(router, 10_000 * USDC);
    stop_cheat_caller_address(usdc);
    let (amount0, amount1) = if paved < usdc {
        (800_000 * PAVED, 10_000 * USDC)
    } else {
        (10_000 * USDC, 800_000 * PAVED)
    };
    start_cheat_caller_address(router, owner);
    IMockRouterDispatcher { contract_address: router }.add_liquidity(amount0, amount1);
    stop_cheat_caller_address(router);
    start_cheat_caller_address(vault, owner);
    IERC4626Dispatcher { contract_address: vault }.deposit(200_000 * PAVED, owner);
    stop_cheat_caller_address(vault);
    let pool_key = IMockRouterDispatcher { contract_address: router }.pool_key();
    let mut calldata: Array<felt252> = array![
        owner.into(), paved.into(), usdc.into(), vault.into(), router.into(),
    ];
    pool_key.serialize(ref calldata);
    0_u256.serialize(ref calldata);
    decided().serialize(ref calldata);
    MEAN0.serialize(ref calldata);
    LAUNCH_RATE.serialize(ref calldata);
    deploy("Economy", calldata)
}
