//! `Guild` (#1195, C3; `docs/architecture/social.md`, as built).
//!
//! - Parity with game-core (`contracts/fixtures/guild.json`, `packages/game-core/scripts/
//!   guild-fixture.ts`): every case of `social/guild.ts`'s refusals and names replayed against
//!   `paved::guild::rules`, and the table of reasons to errors.
//! - The signed messages against the `protocol` crate's vectors (`services/fixtures/
//!   typed-data.json`): their struct hashes, message hashes and signatures.
//! - The contract: each entry point, each right refused below its rank, each refusal of a signed
//!   message (used, expired, cancelled, forged), the switch of guild in one call, the rotation.

use core::ecdsa::check_ecdsa_signature;
use core::num::traits::Zero;
use paved::components::guild::GuildComponent::{
    Event as GuildEvent, GuildCreated, LeaderChanged, MemberJoined, MemberLeft, RotationClaimed,
};
use paved::components::guild::{
    IGuildDispatcher, IGuildDispatcherTrait, IGuildSafeDispatcher, IGuildSafeDispatcherTrait,
    VIA_INVITATION, VIA_OPEN, VIA_REQUEST,
};
use paved::components::signed::message_hash;
use paved::guild::messages::{
    DOMAIN, INVITATION_TYPE_HASH, Invitation, JOIN_REQUEST_TYPE_HASH, JoinRequest, invitation_hash,
    request_hash,
};
use paved::guild::packing::GuildTrait;
use paved::guild::rules::{
    LAST_SHARED, LEADER, MEMBER, OFFICER, OK, RECRUIT, SIGNED_TTL_S, VETERAN,
    accept_invitation_refusal, accept_request_refusal, create_refusal, demote_refusal,
    edit_settings_refusal, error, invite_refusal, join_refusal, kick_refusal, leave_refusal,
    make_leader_refusal, name_check, needs_crowns, needs_level, promote_refusal, requirements_unmet,
    settings_refusal,
};
use paved::mocks::level::{ILevelMockDispatcher, ILevelMockDispatcherTrait};
use paved::mocks::standing::{IStandingMockDispatcher, IStandingMockDispatcherTrait};
use paved::ports::roster::{IRosterDispatcher, IRosterDispatcherTrait, unpack as unpack_roster};
use paved::systems::guild::Guild::Event as ContractEvent;
use paved::systems::guild::{IGuildWiringDispatcher, IGuildWiringDispatcherTrait};
use snforge_std::fs::{FileParser, FileTrait};
use snforge_std::signature::SignerTrait;
use snforge_std::signature::stark_curve::{StarkCurveKeyPairImpl, StarkCurveSignerImpl};
use snforge_std::{
    CheatSpan, ContractClassTrait, DeclareResultTrait, EventSpyAssertionsTrait,
    cheat_caller_address, declare, spy_events, start_cheat_block_timestamp_global,
    start_cheat_caller_address, stop_cheat_caller_address,
};
use starknet::ContractAddress;

// Parity with game-core

/// `contracts/fixtures/guild.json`, its keys in alphabetical order (`read_json`).
#[derive(Drop, Serde)]
struct GuildFixture {
    cases: Array<felt252>,
    errors: Array<ByteArray>,
    name_keys: Array<ByteArray>,
    name_reasons: Array<felt252>,
    names: Array<ByteArray>,
    reasons: Array<ByteArray>,
    version: felt252,
}

const CASE_WIDTH: u32 = 10;

fn fixture() -> GuildFixture {
    FileParser::<GuildFixture>::parse_json(@FileTrait::new("fixtures/guild.json")).unwrap()
}

/// A short string's felt from its bytes (at most 31).
fn felt_of(text: @ByteArray) -> felt252 {
    let mut value: felt252 = 0;
    for i in 0..text.len() {
        value = value * 256 + text.at(i).unwrap().into();
    }
    value
}

fn u8_of(value: felt252) -> u8 {
    value.try_into().unwrap()
}

fn u16_of(value: felt252) -> u16 {
    value.try_into().unwrap()
}

fn u32_of(value: felt252) -> u32 {
    value.try_into().unwrap()
}

fn u64_of(value: felt252) -> u64 {
    value.try_into().unwrap()
}

/// The reason of one case, by the contract's rules (as the contract composes them).
fn replay(row: Span<felt252>) -> u8 {
    let fn_id = *row.at(0);
    let a = |i: u32| -> felt252 {
        *row.at(i + 1)
    };
    if fn_id == 1 {
        let emblem = u32_of(a(0))
            + u32_of(a(1)) * 0x100
            + u32_of(a(2)) * 0x10000
            + u32_of(a(3)) * 0x1000000;
        settings_refusal(emblem, u8_of(a(4)), u16_of(a(5)), u32_of(a(6)))
    } else if fn_id == 2 {
        let last = if a(2) == 1 {
            u64_of(a(3))
        } else {
            0
        };
        create_refusal(a(0) == 1, u16_of(a(1)), last, u64_of(a(4)))
    } else if fn_id == 3 {
        let code = join_refusal(u32_of(a(0)), u32_of(a(1)), u8_of(a(2)), u8_of(a(3)));
        if code != OK {
            return code;
        }
        let (min_level, min_crowns) = (u16_of(a(4)), u32_of(a(5)));
        let level = if needs_level(min_level) {
            u16_of(a(6))
        } else {
            min_level
        };
        let crowns = if needs_crowns(min_crowns) {
            u32_of(a(7))
        } else {
            0
        };
        requirements_unmet(level, crowns, min_level, min_crowns)
    } else if fn_id == 4 {
        accept_request_refusal(u8_of(a(0)), u8_of(a(1)), a(2) == 1)
    } else if fn_id == 5 {
        invite_refusal(u8_of(a(0)), a(1) == 1, u8_of(a(2)))
    } else if fn_id == 6 {
        let expired = !paved::components::signed::is_open(
            u64_of(a(0)) + SIGNED_TTL_S, u64_of(a(1)),
        );
        accept_invitation_refusal(expired, u8_of(a(2)), a(3) == 1, u8_of(a(4)), u8_of(a(5)))
    } else if fn_id == 7 {
        let last = if a(2) == 1 {
            u64_of(a(3))
        } else {
            0
        };
        kick_refusal(a(0) == 1, u8_of(a(1)), last, u8_of(a(4)), u64_of(a(5)))
    } else if fn_id == 8 {
        promote_refusal(a(0) == 1, u8_of(a(1)), u8_of(a(2)))
    } else if fn_id == 9 {
        demote_refusal(a(0) == 1, u8_of(a(1)), u8_of(a(2)))
    } else if fn_id == 10 {
        make_leader_refusal(a(0) == 1, u8_of(a(1)))
    } else if fn_id == 11 {
        leave_refusal(u8_of(a(0)), u8_of(a(1)))
    } else if fn_id == 12 {
        edit_settings_refusal(u8_of(a(0)))
    } else {
        assert(fn_id == 13, 'unknown function');
        requirements_unmet(u16_of(a(0)), u32_of(a(1)), u16_of(a(2)), u32_of(a(3)))
    }
}

#[test]
fn test_parity_cases() {
    let fixture = fixture();
    assert_eq!(fixture.version, 1);
    let cases = fixture.cases.span();
    assert!(cases.len() % CASE_WIDTH == 0);
    let mut at = 0;
    let mut count: u32 = 0;
    while at < cases.len() {
        let row = cases.slice(at, CASE_WIDTH);
        let expected = u8_of(*row.at(CASE_WIDTH - 1));
        let got = replay(row);
        if got != expected {
            println!("case {}: function {}, expected {}, got {}", count, *row.at(0), expected, got);
        }
        assert_eq!(got, expected);
        at += CASE_WIDTH;
        count += 1;
    }
    assert!(count > 500);
}

#[test]
fn test_parity_names() {
    let fixture = fixture();
    for i in 0..fixture.names.len() {
        let name = felt_of(fixture.names.at(i));
        let (code, key) = name_check(name);
        assert_eq!(code, u8_of(*fixture.name_reasons.at(i)));
        assert_eq!(key, felt_of(fixture.name_keys.at(i)));
    }
}

#[test]
fn test_parity_reasons_and_errors() {
    let fixture = fixture();
    assert_eq!(fixture.reasons.len(), LAST_SHARED.into());
    assert_eq!(fixture.errors.len(), LAST_SHARED.into());
    for code in 1..=LAST_SHARED {
        let i: u32 = (code - 1).into();
        assert_eq!(felt_of(fixture.errors.at(i)), error(code));
    }
    assert_eq!(fixture.reasons.at(14), @"rank");
    assert_eq!(fixture.reasons.at(9), @"full");
}

// The signed messages against the protocol crate's vectors

fn felt_address(value: felt252) -> ContractAddress {
    value.try_into().unwrap()
}

const VECTOR_GUILD: felt252 = 0x7e1d5a3b2c4f60918273645566778899aabbccddeeff00112233445566778;
const KEY0: felt252 = 0x102b00701bf48a06074e18cb108efe9dc20b3c97367b182f2d97dc593f491dc;
const KEY1: felt252 = 0xd17b1c22f2da250b982552d5140d724ea7f60c78ba83076d4133f00ea0260f;
const PUBLIC0: felt252 = 0x499f65ae2f71d5298d2d88823b2e5e19596a71aac1984710479e406a002439;
const PUBLIC1: felt252 = 0x48f39de69217a91a1d8bd4cb20d449612c49950bff89cfab6cc6fd3eef7661c;

#[test]
fn test_type_hashes_are_the_encoded_types() {
    assert_eq!(
        JOIN_REQUEST_TYPE_HASH,
        selector!(
            "\"JoinRequest\"(\"guild\":\"ContractAddress\",\"guild_id\":\"u128\",\"player\":\"ContractAddress\",\"nonce\":\"u128\",\"expiry\":\"timestamp\")",
        ),
    );
    assert_eq!(
        INVITATION_TYPE_HASH,
        selector!(
            "\"Invitation\"(\"guild\":\"ContractAddress\",\"guild_id\":\"u128\",\"inviter\":\"ContractAddress\",\"invitee\":\"ContractAddress\",\"nonce\":\"u128\",\"expiry\":\"timestamp\")",
        ),
    );
}

#[test]
fn test_join_requests_match_the_vectors() {
    let guild = felt_address(VECTOR_GUILD);
    let r0 = JoinRequest { guild_id: 7, player: felt_address(KEY0), nonce: 0, expiry: 1796716800 };
    let h0 = request_hash(guild, @r0);
    assert_eq!(h0, 0x4c9ff91eb70cad1b4a387a8cc7ee4828d4ec5fb94d7e6ea02b09b689b0c0ea);
    let m0 = message_hash(DOMAIN, 'SN_SEPOLIA', felt_address(KEY0), h0);
    assert_eq!(m0, 0x22883b2ea271a62a374df8b8a57f7dc36e3ad2ab17612eb6471da1486fcec21);
    assert!(
        check_ecdsa_signature(
            m0,
            PUBLIC0,
            0x18a963f8b859836d01cc08624fbafbd046324db2f2869eeae1035a71c08694f,
            0x6a08d3bdeaca5c8e9b07c150a3eef54e146f5a0d980f3b082388b8f41a65e30,
        ),
    );
    let r1 = JoinRequest {
        guild_id: 0xffffffff,
        player: felt_address(KEY1),
        nonce: 0xffffffff,
        expiry: 0xffffffffffffffff,
    };
    let h1 = request_hash(guild, @r1);
    assert_eq!(h1, 0x213d19cf7519e7e7040ef2c4b2db9d3e91c926f894670a9fe611bae09581a7d);
    let m1 = message_hash(DOMAIN, 0x50415645445f4c33, felt_address(KEY1), h1);
    assert_eq!(m1, 0x788fc685fddf63752455386f0880ab0c205216b5c6f3133a88bea71bcc27a3f);
    assert!(
        check_ecdsa_signature(
            m1,
            PUBLIC1,
            0x3f5d22425395cf95b2134e0d8ac3539b3891706b4688bcd6c2634ec3cf7733d,
            0x5ab9f333c6e536d08543283558eec7392057dc885e5b36fa7c70d1cba2b466c,
        ),
    );
}

#[test]
fn test_invitations_match_the_vectors() {
    let guild = felt_address(VECTOR_GUILD);
    let i0 = Invitation {
        guild_id: 7,
        inviter: felt_address(KEY0),
        invitee: felt_address(KEY1),
        nonce: 3,
        expiry: 1796716800,
    };
    let h0 = invitation_hash(guild, @i0);
    assert_eq!(h0, 0x4227007d8a4ba2c5e19b995cf216d4a49ae514cf5e8d344260cbc2c04a8f596);
    let m0 = message_hash(DOMAIN, 'SN_SEPOLIA', felt_address(KEY0), h0);
    assert_eq!(m0, 0x4e09d1fba439a143623ebe3652a84f9c6aa926436268e2e14a5fc69697ac922);
    assert!(
        check_ecdsa_signature(
            m0,
            PUBLIC0,
            0x2f242089ebd2fb3138f13a18802d0eaa8eae87a11e112c34462ad8e90d0a3a6,
            0x4198984a19a59fefc9866814705bc65302a160623c1eb7c2ba94bfa1ddf3c5f,
        ),
    );
    let i1 = Invitation {
        guild_id: 1, inviter: felt_address(KEY1), invitee: felt_address(KEY0), nonce: 0, expiry: 0,
    };
    let h1 = invitation_hash(guild, @i1);
    assert_eq!(h1, 0x1dcd0d1c1980141d30b05e3057b511c0dfa30d9624a644234f9b21f1cd2c939);
    let m1 = message_hash(DOMAIN, 0x50415645445f4c33, felt_address(KEY1), h1);
    assert_eq!(m1, 0x14420183d7d2a68fffa61b5373990e73db6512b5bcfbb96544f7a05c6baced0);
    assert!(
        check_ecdsa_signature(
            m1,
            PUBLIC1,
            0x26ddcbc4607a7bcdc8a047255b2180964808f0a426ffad832a57e5ee9c56fff,
            0x1b83b84d3d755acd805957615968a267b80300106389ecee54dec3a4db52e92,
        ),
    );
}

// The contract

/// The tests' start: a time far from 0, a Monday.
pub const T0: u64 = 1_800_000_000;
const DAY: u64 = 86_400;
const IRON: felt252 = 'Iron Quay';

fn OWNER() -> ContractAddress {
    'OWNER'.try_into().unwrap()
}

#[derive(Copy, Drop)]
pub struct World {
    pub guild: ContractAddress,
    pub level: ContractAddress,
    pub standing: ContractAddress,
}

fn deploy(name: ByteArray, calldata: Array<felt252>) -> ContractAddress {
    let class = declare(name).unwrap().contract_class();
    let (address, _) = class.deploy(@calldata).unwrap();
    address
}

/// `Guild` wired to the level and standing stand-ins, at `T0`.
pub fn world() -> World {
    start_cheat_block_timestamp_global(T0);
    let level = deploy("LevelMock", array![]);
    let standing = deploy("StandingMock", array![]);
    let guild = deploy("Guild", array![OWNER().into()]);
    let wiring = IGuildWiringDispatcher { contract_address: guild };
    start_cheat_caller_address(guild, OWNER());
    wiring.set_account(level);
    wiring.set_matchmaker(standing);
    stop_cheat_caller_address(guild);
    World { guild, level, standing }
}

/// The secret key of the `k`-th player.
fn secret(k: u32) -> felt252 {
    0x5eed0000 + k.into()
}

/// The `k`-th player: an account of their own key.
pub fn player(k: u32) -> ContractAddress {
    let key = StarkCurveKeyPairImpl::from_secret_key(secret(k));
    let class = declare("SignerMock").unwrap().contract_class();
    let (address, _) = class
        .deploy_at(@array![key.public_key], felt_address(0x7e55 + k.into()))
        .unwrap();
    address
}

/// `k`'s signature of a struct hash, under the Guild's domain on the test chain.
fn sign(k: u32, signer: ContractAddress, struct_hash: felt252) -> Array<felt252> {
    let key = StarkCurveKeyPairImpl::from_secret_key(secret(k));
    let hash = message_hash(DOMAIN, starknet::get_tx_info().unbox().chain_id, signer, struct_hash);
    let (r, s) = key.sign(hash).unwrap();
    array![r, s]
}

pub fn guilds(w: World) -> IGuildDispatcher {
    IGuildDispatcher { contract_address: w.guild }
}

fn safe(w: World) -> IGuildSafeDispatcher {
    IGuildSafeDispatcher { contract_address: w.guild }
}

pub fn as_(w: World, who: ContractAddress) {
    start_cheat_caller_address(w.guild, who);
}

pub fn set_level(w: World, who: ContractAddress, level: u16) {
    ILevelMockDispatcher { contract_address: w.level }.set_level(who.into(), level);
}

fn set_crowns(w: World, who: ContractAddress, crowns: u32) {
    IStandingMockDispatcher { contract_address: w.standing }.set_crowns(who, crowns);
}

/// `leader` creates an Open guild named `name`, no requirement.
pub fn found(w: World, leader: ContractAddress, name: felt252) -> u32 {
    set_level(w, leader, 2);
    as_(w, leader);
    guilds(w).create(name, 0x08000000, 1, 0, 0)
}

/// `who` joins `guild_id` (Open).
pub fn enter(w: World, who: ContractAddress, guild_id: u32) {
    as_(w, who);
    guilds(w).join(guild_id);
}

/// `leader` raises `who` (a Recruit) to `rank` (at most Officer).
pub fn raise(w: World, leader: ContractAddress, who: ContractAddress, rank: u8) {
    as_(w, leader);
    let mut r = RECRUIT;
    while r < rank {
        guilds(w).promote(who);
        r += 1;
    }
}

fn expect<T, +Drop<T>>(result: Result<T, Array<felt252>>, err: felt252) {
    match result {
        Result::Ok(_) => panic!("expected {}", err),
        Result::Err(data) => assert_eq!(*data.at(0), err),
    }
}

fn request(w: World, k: u32, who: ContractAddress, guild_id: u32) -> (JoinRequest, Array<felt252>) {
    let nonce = guilds(w).membership(who).nonce;
    let r = JoinRequest { guild_id, player: who, nonce, expiry: T0 + 7 * DAY };
    let signature = sign(k, who, request_hash(w.guild, @r));
    (r, signature)
}

fn invitation(
    w: World, k: u32, inviter: ContractAddress, invitee: ContractAddress, guild_id: u32,
) -> (Invitation, Array<felt252>) {
    let nonce = guilds(w).membership(invitee).nonce;
    let i = Invitation { guild_id, inviter, invitee, nonce, expiry: T0 + 7 * DAY };
    let signature = sign(k, inviter, invitation_hash(w.guild, @i));
    (i, signature)
}

#[test]
fn test_create_a_guild() {
    let w = world();
    let leader = player(1);
    set_level(w, leader, 2);
    let mut spy = spy_events();
    as_(w, leader);
    let id = guilds(w).create(IRON, 0x08010203, 2, 5, 300);
    assert_eq!(id, 1);
    let g = guilds(w).guild(id);
    assert!(g.live);
    assert_eq!((g.join_type, g.min_level, g.min_crowns, g.emblem), (2, 5, 300, 0x08010203));
    assert_eq!(g.members(), 1);
    let m = guilds(w).membership(leader);
    assert_eq!((m.guild, m.rank, m.nonce, m.joined_at, m.last_created_at), (1, LEADER, 1, T0, T0));
    assert_eq!(guilds(w).guild_of_name('iRON qUAY'), 1);
    assert_eq!(guilds(w).guild_count(), 1);
    let (guild, rank, joined) = unpack_roster(
        IRosterDispatcher { contract_address: w.guild }.member(leader),
    );
    assert_eq!((guild, rank, joined), (1, LEADER, T0));
    spy
        .assert_emitted(
            @array![
                (
                    w.guild,
                    ContractEvent::GuildEvent(
                        GuildEvent::GuildCreated(
                            GuildCreated {
                                guild_id: 1,
                                leader,
                                name: IRON,
                                emblem: 0x08010203,
                                join_type: 2,
                                min_level: 5,
                                min_crowns: 300,
                            },
                        ),
                    ),
                ),
            ],
        );
}

#[test]
#[feature("safe_dispatcher")]
fn test_create_refusals() {
    let w = world();
    let a = player(1);
    let b = player(2);
    // Level 1: too low (the level read: the stand-in's default)
    as_(w, a);
    expect(safe(w).create(IRON, 0, 1, 0, 0), 'Guild: level too low');
    set_level(w, a, 2);
    expect(safe(w).create('Ab', 0, 1, 0, 0), 'Guild: name length');
    expect(safe(w).create('Iron-Quay', 0, 1, 0, 0), 'Guild: name chars');
    expect(safe(w).create('Iron  Quay', 0, 1, 0, 0), 'Guild: name not normal');
    expect(safe(w).create(IRON, 24, 1, 0, 0), 'Guild: emblem');
    expect(safe(w).create(IRON, 0, 4, 0, 0), 'Guild: join type');
    expect(safe(w).create(IRON, 0, 1, 21, 0), 'Guild: requirements');
    expect(safe(w).create(IRON, 0, 1, 0, 10_001), 'Guild: requirements');
    guilds(w).create(IRON, 0, 1, 0, 0);
    expect(safe(w).create('Other', 0, 1, 0, 0), 'Guild: already in a guild');
    // The name whatever its case
    set_level(w, b, 2);
    as_(w, b);
    expect(safe(w).create('IRON QUAY', 0, 1, 0, 0), 'Guild: name taken');
    // One a day: disband, then create again
    as_(w, a);
    guilds(w).disband('iron quay');
    expect(safe(w).create('Other', 0, 1, 0, 0), 'Guild: create too soon');
    start_cheat_block_timestamp_global(T0 + DAY);
    assert_eq!(guilds(w).create(IRON, 0, 1, 0, 0), 2);
}

#[test]
#[feature("safe_dispatcher")]
fn test_join_an_open_guild_and_its_requirements() {
    let w = world();
    let leader = player(1);
    let id = found(w, leader, IRON);
    // No requirement: no read (the stand-ins are unwired in a fresh contract would revert)
    let a = player(2);
    let mut spy = spy_events();
    enter(w, a, id);
    spy
        .assert_emitted(
            @array![
                (
                    w.guild,
                    ContractEvent::GuildEvent(
                        GuildEvent::MemberJoined(
                            MemberJoined { guild_id: id, player: a, via: VIA_OPEN, by: a },
                        ),
                    ),
                ),
            ],
        );
    assert_eq!(guilds(w).guild(id).members(), 2);
    let m = guilds(w).membership(a);
    assert_eq!((m.guild, m.rank, m.nonce), (id, RECRUIT, 1));
    expect(safe(w).join(id), 'Guild: member already');
    // Requirements: level 5, 300 crowns
    as_(w, leader);
    guilds(w).update_settings(0, 1, 5, 300);
    let b = player(3);
    as_(w, b);
    expect(safe(w).join(id), 'Guild: level too low');
    set_level(w, b, 5);
    expect(safe(w).join(id), 'Guild: crowns too low');
    set_crowns(w, b, 300);
    guilds(w).join(id);
    // By request, invite only, not found
    as_(w, leader);
    guilds(w).update_settings(0, 2, 0, 0);
    let c = player(4);
    as_(w, c);
    expect(safe(w).join(id), 'Guild: by request');
    as_(w, leader);
    guilds(w).update_settings(0, 3, 0, 0);
    as_(w, c);
    expect(safe(w).join(id), 'Guild: invite only');
    expect(safe(w).join(9), 'Guild: not found');
}

#[test]
fn test_a_guild_without_requirements_makes_no_call() {
    // A Guild with no wiring: any read would revert ('Guild: no account', 'Guild: no matchmaker')
    start_cheat_block_timestamp_global(T0);
    let guild = deploy("Guild", array![OWNER().into()]);
    let level = deploy("LevelMock", array![]);
    let w = World { guild, level, standing: level };
    let wiring = IGuildWiringDispatcher { contract_address: guild };
    start_cheat_caller_address(guild, OWNER());
    wiring.set_account(level);
    stop_cheat_caller_address(guild);
    let id = found(w, player(1), IRON);
    enter(w, player(2), id);
    assert_eq!(guilds(w).guild(id).members(), 2);
}

#[test]
#[feature("safe_dispatcher")]
fn test_a_guild_is_full_at_50() {
    let w = world();
    let id = found(w, player(1), IRON);
    for k in 2..51_u32 {
        enter(w, player(k), id);
    }
    assert_eq!(guilds(w).guild(id).members(), 50);
    as_(w, player(51));
    expect(safe(w).join(id), 'Guild: full');
}

#[test]
#[feature("safe_dispatcher")]
fn test_accept_a_request() {
    let w = world();
    let leader = player(1);
    let id = found(w, leader, IRON);
    let veteran = player(2);
    let member = player(3);
    enter(w, veteran, id);
    enter(w, member, id);
    raise(w, leader, veteran, VETERAN);
    raise(w, leader, member, MEMBER);
    as_(w, leader);
    guilds(w).update_settings(0, 2, 0, 0);
    let applicant = player(4);
    let (r, signature) = request(w, 4, applicant, id);
    // A Member does not answer requests
    as_(w, member);
    expect(safe(w).accept_request(r, signature.span()), 'Guild: rank too low');
    // A forged signature: signed by another key
    let forged = sign(5, applicant, request_hash(w.guild, @r));
    as_(w, veteran);
    expect(safe(w).accept_request(r, forged.span()), 'Signed: bad signature');
    let mut spy = spy_events();
    guilds(w).accept_request(r, signature.span());
    spy
        .assert_emitted(
            @array![
                (
                    w.guild,
                    ContractEvent::GuildEvent(
                        GuildEvent::MemberJoined(
                            MemberJoined {
                                guild_id: id, player: applicant, via: VIA_REQUEST, by: veteran,
                            },
                        ),
                    ),
                ),
            ],
        );
    assert_eq!(guilds(w).membership(applicant).guild, id);
    // Used: its nonce is spent
    as_(w, applicant);
    guilds(w).leave();
    as_(w, veteran);
    expect(safe(w).accept_request(r, signature.span()), 'Signed: bad nonce');
}

#[test]
#[feature("safe_dispatcher")]
fn test_a_request_expires_and_is_cancelled() {
    let w = world();
    let leader = player(1);
    let id = found(w, leader, IRON);
    let applicant = player(2);
    let (r, signature) = request(w, 2, applicant, id);
    // Cancelled: the nonce raised
    as_(w, applicant);
    assert_eq!(guilds(w).cancel_signed(), 1);
    as_(w, leader);
    expect(safe(w).accept_request(r, signature.span()), 'Signed: bad nonce');
    // Expired: at its expiry
    let (r, signature) = request(w, 2, applicant, id);
    start_cheat_block_timestamp_global(r.expiry);
    expect(safe(w).accept_request(r, signature.span()), 'Signed: expired');
    // An expiry further than 7 days
    start_cheat_block_timestamp_global(T0);
    let far = JoinRequest {
        guild_id: r.guild_id, player: r.player, nonce: r.nonce, expiry: T0 + 7 * DAY + 1,
    };
    let signature = sign(2, applicant, request_hash(w.guild, @far));
    expect(safe(w).accept_request(far, signature.span()), 'Signed: expiry too far');
    // The requirements are checked at the acceptance
    guilds(w).update_settings(0, 2, 3, 0);
    let (r, signature) = request(w, 2, applicant, id);
    expect(safe(w).accept_request(r, signature.span()), 'Guild: level too low');
    set_level(w, applicant, 3);
    guilds(w).accept_request(r, signature.span());
}

#[test]
#[feature("safe_dispatcher")]
fn test_accept_an_invitation() {
    let w = world();
    let leader = player(1);
    let id = found(w, leader, IRON);
    let recruit = player(2);
    let member = player(3);
    enter(w, recruit, id);
    enter(w, member, id);
    raise(w, leader, member, MEMBER);
    // Invite only, requirements waived
    as_(w, leader);
    guilds(w).update_settings(0, 3, 20, 10_000);
    let invitee = player(4);
    // A Recruit does not invite
    let (i, signature) = invitation(w, 2, recruit, invitee, id);
    as_(w, invitee);
    expect(safe(w).accept_invitation(i, signature.span(), 0), 'Guild: rank too low');
    let (i, signature) = invitation(w, 3, member, invitee, id);
    // Only the invitee redeems it
    as_(w, recruit);
    expect(safe(w).accept_invitation(i, signature.span(), 0), 'Guild: not the invitee');
    as_(w, invitee);
    let mut spy = spy_events();
    guilds(w).accept_invitation(i, signature.span(), 0);
    spy
        .assert_emitted(
            @array![
                (
                    w.guild,
                    ContractEvent::GuildEvent(
                        GuildEvent::MemberJoined(
                            MemberJoined {
                                guild_id: id, player: invitee, via: VIA_INVITATION, by: member,
                            },
                        ),
                    ),
                ),
            ],
        );
    // Used
    expect(safe(w).accept_invitation(i, signature.span(), 0), 'Signed: bad nonce');
}

#[test]
#[feature("safe_dispatcher")]
fn test_an_invitation_switches_guild_in_one_call() {
    let w = world();
    let a = player(1);
    let b = player(2);
    let first = found(w, a, IRON);
    start_cheat_block_timestamp_global(T0 + 1);
    let second = found(w, b, 'Stone Ward');
    let mover = player(3);
    enter(w, mover, first);
    // A member of another guild: leaves it in the same call
    let (i, signature) = invitation(w, 2, b, mover, second);
    as_(w, mover);
    let mut spy = spy_events();
    guilds(w).accept_invitation(i, signature.span(), 0);
    spy
        .assert_emitted(
            @array![
                (
                    w.guild,
                    ContractEvent::GuildEvent(
                        GuildEvent::MemberLeft(MemberLeft { guild_id: first, player: mover }),
                    ),
                ),
            ],
        );
    assert_eq!(guilds(w).guild(first).members(), 1);
    assert_eq!(guilds(w).guild(second).members(), 2);
    // A leader with others must transfer first
    let (i, signature) = invitation(w, 1, a, b, first);
    as_(w, b);
    expect(
        safe(w).accept_invitation(i, signature.span(), 'Stone Ward'), 'Guild: leader must transfer',
    );
    // A leader alone disbands their guild in the same call, with its name
    as_(w, mover);
    guilds(w).leave();
    let (i, signature) = invitation(w, 1, a, b, first);
    as_(w, b);
    expect(safe(w).accept_invitation(i, signature.span(), 'Iron Quay'), 'Guild: not the name');
    guilds(w).accept_invitation(i, signature.span(), 'stone ward');
    assert!(!guilds(w).guild(second).live);
    assert_eq!(guilds(w).guild_of_name('Stone Ward'), 0);
    let m = guilds(w).membership(b);
    assert_eq!((m.guild, m.rank), (first, RECRUIT));
}

#[test]
#[feature("safe_dispatcher")]
fn test_kick_by_rank_and_the_officers_delay() {
    let w = world();
    let leader = player(1);
    let id = found(w, leader, IRON);
    let officer = player(2);
    let veteran = player(3);
    let r1 = player(4);
    let r2 = player(5);
    for p in array![officer, veteran, r1, r2] {
        enter(w, p, id);
    }
    raise(w, leader, officer, OFFICER);
    raise(w, leader, veteran, VETERAN);
    // Below Officer: no kick
    as_(w, veteran);
    expect(safe(w).kick(r1), 'Guild: rank too low');
    // Not above
    as_(w, officer);
    expect(safe(w).kick(leader), 'Guild: rank not above');
    expect(safe(w).kick(officer), 'Guild: self');
    expect(safe(w).kick(player(9)), 'Guild: not a member');
    guilds(w).kick(r1);
    assert_eq!(guilds(w).membership(r1).guild, 0);
    assert_eq!(guilds(w).membership(r1).nonce, 2);
    expect(safe(w).kick(r2), 'Guild: kick too soon');
    start_cheat_block_timestamp_global(T0 + 1_200);
    guilds(w).kick(r2);
    // The leader has no delay
    as_(w, leader);
    guilds(w).kick(veteran);
    guilds(w).kick(officer);
    assert_eq!(guilds(w).guild(id).members(), 1);
}

#[test]
#[feature("safe_dispatcher")]
fn test_promote_demote_and_make_leader() {
    let w = world();
    let leader = player(1);
    let id = found(w, leader, IRON);
    let officer = player(2);
    let a = player(3);
    enter(w, officer, id);
    enter(w, a, id);
    raise(w, leader, officer, OFFICER);
    as_(w, leader);
    expect(safe(w).promote(officer), 'Guild: top rank');
    // An officer promotes up to Veteran
    as_(w, officer);
    guilds(w).promote(a);
    guilds(w).promote(a);
    assert_eq!(guilds(w).membership(a).rank, VETERAN);
    expect(safe(w).promote(a), 'Guild: top rank');
    guilds(w).demote(a);
    guilds(w).demote(a);
    expect(safe(w).demote(a), 'Guild: bottom rank');
    expect(safe(w).make_leader(a), 'Guild: rank too low');
    as_(w, a);
    expect(safe(w).promote(officer), 'Guild: rank too low');
    // The transfer
    as_(w, leader);
    expect(safe(w).make_leader(leader), 'Guild: self');
    let mut spy = spy_events();
    guilds(w).make_leader(a);
    spy
        .assert_emitted(
            @array![
                (
                    w.guild,
                    ContractEvent::GuildEvent(
                        GuildEvent::LeaderChanged(
                            LeaderChanged { guild_id: id, from: leader, to: a, cause: 1 },
                        ),
                    ),
                ),
            ],
        );
    assert_eq!(guilds(w).membership(leader).rank, OFFICER);
    assert_eq!(guilds(w).membership(a).rank, LEADER);
    let g = guilds(w).guild(id);
    assert_eq!((g.members(), g.count(OFFICER), g.count(RECRUIT)), (3, 2, 0));
}

#[test]
#[feature("safe_dispatcher")]
fn test_leave_and_disband() {
    let w = world();
    let leader = player(1);
    let id = found(w, leader, IRON);
    let a = player(2);
    enter(w, a, id);
    as_(w, leader);
    expect(safe(w).leave(), 'Guild: leader must transfer');
    expect(safe(w).disband(IRON), 'Guild: leader must transfer');
    as_(w, a);
    expect(safe(w).disband(IRON), 'Guild: rank too low');
    guilds(w).leave();
    expect(safe(w).leave(), 'Guild: not a member');
    as_(w, leader);
    expect(safe(w).leave(), 'Guild: disband instead');
    expect(safe(w).disband('Stone Ward'), 'Guild: not the name');
    guilds(w).disband(IRON);
    assert!(!guilds(w).guild(id).live);
    assert_eq!(guilds(w).guild_of_name(IRON), 0);
    // The name is free again
    start_cheat_block_timestamp_global(T0 + DAY);
    assert_eq!(found(w, a, 'IRON QUAY'), 2);
}

#[test]
#[feature("safe_dispatcher")]
fn test_the_rotation() {
    let w = world();
    let leader = player(1);
    let id = found(w, leader, IRON);
    let first = player(2);
    let second = player(3);
    let other = player(4);
    enter(w, first, id);
    start_cheat_block_timestamp_global(T0 + 10);
    enter(w, second, id);
    enter(w, other, id);
    raise(w, leader, second, OFFICER);
    raise(w, leader, first, OFFICER);
    // The leader seen 34 days ago: active
    start_cheat_block_timestamp_global(T0 + 34 * DAY);
    as_(w, other);
    expect(safe(w).claim_rotation(id, second), 'Guild: leader active');
    start_cheat_block_timestamp_global(T0 + 35 * DAY);
    // Only a member of the highest rank present
    expect(safe(w).claim_rotation(id, other), 'Guild: not the heir');
    guilds(w).claim_rotation(id, second);
    expect(safe(w).claim_rotation(id, second), 'Guild: rotation open');
    // The leader's check-in closes it
    as_(w, leader);
    guilds(w).check_in();
    assert_eq!(guilds(w).rotation(id), (Zero::zero(), 0));
    // Claimed again, contested with the earlier heir
    start_cheat_block_timestamp_global(T0 + 70 * DAY);
    as_(w, other);
    guilds(w).claim_rotation(id, second);
    as_(w, second);
    expect(safe(w).contest_rotation(id, second), 'Guild: not the heir');
    let mut spy = spy_events();
    guilds(w).contest_rotation(id, first);
    spy
        .assert_emitted(
            @array![
                (
                    w.guild,
                    ContractEvent::GuildEvent(
                        GuildEvent::RotationClaimed(
                            RotationClaimed { guild_id: id, heir: first, by: second },
                        ),
                    ),
                ),
            ],
        );
    expect(safe(w).finish_rotation(id, leader), 'Guild: rotation open');
    start_cheat_block_timestamp_global(T0 + 71 * DAY);
    expect(safe(w).contest_rotation(id, first), 'Guild: window closed');
    as_(w, other);
    expect(safe(w).finish_rotation(id, second), 'Guild: not the leader');
    assert!(guilds(w).finish_rotation(id, leader));
    assert_eq!(guilds(w).membership(first).rank, LEADER);
    assert_eq!(guilds(w).membership(leader).rank, OFFICER);
    expect(safe(w).finish_rotation(id, first), 'Guild: no rotation');
}

#[test]
fn test_a_rotation_whose_heir_left_closes() {
    let w = world();
    let leader = player(1);
    let id = found(w, leader, IRON);
    let heir = player(2);
    enter(w, heir, id);
    start_cheat_block_timestamp_global(T0 + 35 * DAY);
    as_(w, heir);
    guilds(w).claim_rotation(id, heir);
    guilds(w).leave();
    start_cheat_block_timestamp_global(T0 + 36 * DAY);
    assert!(!guilds(w).finish_rotation(id, leader));
    assert_eq!(guilds(w).membership(leader).rank, LEADER);
    assert_eq!(guilds(w).rotation(id), (Zero::zero(), 0));
}

/// A signer whose `is_valid_signature` calls back into the Guild (`ReentrantSignerMock`): it joins
/// guild `target` and creates a guild during the acceptance. The signature is checked after every
/// write, so the callback finds the player in their new guild and is refused; no count moves.
/// The next call to the Guild only is `who`'s.
fn once(w: World, who: ContractAddress) {
    stop_cheat_caller_address(w.guild);
    cheat_caller_address(w.guild, who, CheatSpan::TargetCalls(1));
}

fn reentrant_player(w: World, k: u32, target: u32) -> ContractAddress {
    let key = StarkCurveKeyPairImpl::from_secret_key(secret(k));
    let class = declare("ReentrantSignerMock").unwrap().contract_class();
    let (address, _) = class
        .deploy_at(
            @array![key.public_key, w.guild.into(), target.into()], felt_address(0x7e55 + k.into()),
        )
        .unwrap();
    set_level(w, address, 20);
    address
}

#[test]
fn test_a_signer_calling_back_during_a_request_changes_nothing_else() {
    let w = world();
    let leader = player(1);
    let first = found(w, leader, IRON);
    let veteran = player(2);
    enter(w, veteran, first);
    raise(w, leader, veteran, VETERAN);
    as_(w, leader);
    guilds(w).update_settings(0, 2, 0, 0);
    start_cheat_block_timestamp_global(T0 + 1);
    let other_leader = player(3);
    let second = found(w, other_leader, 'Stone Ward');
    let applicant = reentrant_player(w, 4, second);
    let (r, signature) = request(w, 4, applicant, first);
    // The acceptance alone is the Veteran's: the callback comes from the applicant's own address
    once(w, veteran);
    guilds(w).accept_request(r, signature.span());
    let m = guilds(w).membership(applicant);
    assert_eq!((m.guild, m.rank, m.last_created_at), (first, RECRUIT, 0));
    assert_eq!(guilds(w).guild(first).members(), 3);
    assert_eq!(guilds(w).guild(second).members(), 1);
    assert_eq!(guilds(w).guild_count(), 2);
    assert_eq!(guilds(w).guild_of_name('Ghost One'), 0);
    // The other guild's leader is alone, and disbands it
    as_(w, other_leader);
    guilds(w).disband('Stone Ward');
}

/// The inviter's account leaves the guild during the invitee's acceptance: its leave counts, and
/// the acceptance's own writes, made before, are not written again over it.
#[test]
fn test_an_inviter_leaving_during_an_invitation_is_counted() {
    let w = world();
    let leader = player(1);
    let first = found(w, leader, IRON);
    let inviter = reentrant_player(w, 3, 0);
    enter(w, inviter, first);
    raise(w, leader, inviter, MEMBER);
    let invitee = player(4);
    let (i, signature) = invitation(w, 3, inviter, invitee, first);
    once(w, invitee);
    guilds(w).accept_invitation(i, signature.span(), 0);
    assert_eq!(guilds(w).membership(invitee).guild, first);
    assert_eq!(guilds(w).membership(inviter).guild, 0);
    let g = guilds(w).guild(first);
    assert_eq!((g.members(), g.count(MEMBER), g.count(RECRUIT)), (2, 0, 1));
}
