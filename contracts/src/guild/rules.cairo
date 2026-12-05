//! The guild rules (#1195, C3; `docs/architecture/social.md`, sections 6 and 7): game-core's
//! `social/guild.ts` with no storage, each check answering a reason code (0: allowed), checked by
//! the parity fixture (`contracts/fixtures/guild.json`, `packages/game-core/scripts/
//! guild-fixture.ts`). `GuildComponent` calls them and reverts with `error(code)`. The codes up to
//! `NOT_FOUND` are the fixture's (`reasons[code - 1]`); the ones after are the contract's own
//! (the name's normal form, the disband, the rotation), which game-core has no function for.

// Reasons (`reasons` of the fixture, in its order)

pub const OK: u8 = 0;
pub const IN_GUILD: u8 = 1;
pub const NOT_IN_GUILD: u8 = 2;
pub const MEMBER_ALREADY: u8 = 3;
pub const NAME_LENGTH: u8 = 4;
pub const NAME_CHARS: u8 = 5;
pub const NAME_TAKEN: u8 = 6;
pub const EMBLEM: u8 = 7;
pub const JOIN_TYPE: u8 = 8;
pub const REQUIREMENTS: u8 = 9;
pub const FULL: u8 = 10;
pub const LEVEL_LOW: u8 = 11;
pub const CROWNS_LOW: u8 = 12;
pub const BY_REQUEST: u8 = 13;
pub const INVITE_ONLY: u8 = 14;
pub const RANK: u8 = 15;
pub const RANK_NOT_ABOVE: u8 = 16;
pub const SELF: u8 = 17;
pub const KICK_COOLDOWN: u8 = 18;
pub const TOP_RANK: u8 = 19;
pub const BOTTOM_RANK: u8 = 20;
pub const LEADER_MUST_TRANSFER: u8 = 21;
pub const INVITE_EXPIRED: u8 = 22;
pub const CREATE_TOO_SOON: u8 = 23;
pub const NOT_FOUND: u8 = 24;
/// The last code of the fixture's table.
pub const LAST_SHARED: u8 = 24;
// The contract's own
pub const NAME_NOT_NORMAL: u8 = 25;
pub const DISBAND_INSTEAD: u8 = 26;
pub const NOT_THE_NAME: u8 = 27;
pub const LEADER_ACTIVE: u8 = 28;
pub const NOT_THE_HEIR: u8 = 29;
pub const ROTATION_OPEN: u8 = 30;
pub const NO_ROTATION: u8 = 31;
pub const NOT_THE_LEADER: u8 = 32;

/// The error a reason reverts with (`errors[code - 1]` of the fixture up to `LAST_SHARED`).
pub fn error(code: u8) -> felt252 {
    match code {
        0 => 0,
        1 => 'Guild: already in a guild',
        2 => 'Guild: not a member',
        3 => 'Guild: member already',
        4 => 'Guild: name length',
        5 => 'Guild: name chars',
        6 => 'Guild: name taken',
        7 => 'Guild: emblem',
        8 => 'Guild: join type',
        9 => 'Guild: requirements',
        10 => 'Guild: full',
        11 => 'Guild: level too low',
        12 => 'Guild: crowns too low',
        13 => 'Guild: by request',
        14 => 'Guild: invite only',
        15 => 'Guild: rank too low',
        16 => 'Guild: rank not above',
        17 => 'Guild: self',
        18 => 'Guild: kick too soon',
        19 => 'Guild: top rank',
        20 => 'Guild: bottom rank',
        21 => 'Guild: leader must transfer',
        22 => 'Signed: expired',
        23 => 'Guild: create too soon',
        24 => 'Guild: not found',
        25 => 'Guild: name not normal',
        26 => 'Guild: disband instead',
        27 => 'Guild: not the name',
        28 => 'Guild: leader active',
        29 => 'Guild: not the heir',
        30 => 'Guild: rotation open',
        31 => 'Guild: no rotation',
        32 => 'Guild: not the leader',
        _ => 'Guild: refused',
    }
}

/// Reverts with `code`'s error unless it is `OK`.
#[inline(always)]
pub fn check(code: u8) {
    if code != OK {
        core::panic_with_felt252(error(code));
    }
}

// Ranks and rights (`GUILD_RANK`, `GUILD_RIGHTS`)

pub const RECRUIT: u8 = 0;
pub const MEMBER: u8 = 1;
pub const VETERAN: u8 = 2;
pub const OFFICER: u8 = 3;
pub const LEADER: u8 = 4;
pub const RIGHT_INVITE: u8 = MEMBER;
pub const RIGHT_ANSWER: u8 = VETERAN;
pub const RIGHT_KICK: u8 = OFFICER;
pub const RIGHT_PROMOTE: u8 = OFFICER;
pub const RIGHT_SETTINGS: u8 = LEADER;

// Limits

/// `GUILD_MAX_MEMBERS`.
pub const MAX_MEMBERS: u8 = 50;
/// `GUILD_NAME_MIN`, `GUILD_NAME_MAX` (bytes: the name is ASCII).
pub const NAME_MIN: u32 = 3;
pub const NAME_MAX: u32 = 20;
/// `GUILD_EMBLEM_ICONS`, `GUILD_EMBLEM_COLOURS`.
pub const EMBLEM_ICONS: u32 = 24;
pub const EMBLEM_COLOURS: u32 = 18;
/// `LEVEL_CAP` (`paved::level::curve`), `GUILD_MAX_CROWNS_REQUIRED`.
pub const MAX_LEVEL_REQUIRED: u16 = 20;
pub const MAX_CROWNS_REQUIRED: u32 = 10_000;
/// The join types (`GuildJoinType`): Open, By request, Invite only.
pub const OPEN: u8 = 1;
pub const REQUEST: u8 = 2;
pub const INVITE: u8 = 3;
/// `GUILD_INVITE_TTL_S`, `GUILD_REQUEST_TTL_S`: 7 days.
pub const SIGNED_TTL_S: u64 = 604_800;
/// `GUILD_KICK_COOLDOWN_S`: 20 minutes.
pub const KICK_COOLDOWN_S: u64 = 1_200;
/// `GUILD_CREATE_MIN_LEVEL`, `GUILD_CREATE_COOLDOWN_S`.
pub const CREATE_MIN_LEVEL: u16 = 2;
pub const CREATE_COOLDOWN_S: u64 = 86_400;
/// `GUILD_LEADER_IDLE_S` in days (the leader's check-in is a day).
pub const LEADER_IDLE_DAYS: u32 = 35;
/// The rotation's window, in seconds (`social.md` 6.4).
pub const ROTATION_WINDOW_S: u64 = 86_400;
/// A day, in seconds.
pub const DAY_S: u64 = 86_400;

// Names

/// A byte's divisor.
const BYTE: NonZero<u128> = 256;

/// A name's reason (`guildNameRefusal` on a name already in its normal form, the index aside) and
/// its key, the lowercased name (`guildNameKey`): ASCII letters, digits and spaces, 3 to 20 bytes,
/// no space at either end and no two in a row (`NAME_NOT_NORMAL`: the client sends
/// `normalGuildName`'s form). The key is 0 when refused. One pass over the name's bytes, at most
/// 20 turns: a longer name is refused before it.
pub fn name_check(name: felt252) -> (u8, felt252) {
    let word: u256 = name.into();
    // A name of more than 20 bytes has a byte at 16 + 4 or above
    if word.high >= 0x100000000 {
        return (NAME_LENGTH, 0);
    }
    let mut low = word.low;
    let mut high = word.high;
    let mut length: u32 = 0;
    let mut bad = false;
    let mut spaced = false;
    // The byte read before (the next one to the right of the name), 0 at the end
    let mut previous: u128 = 0;
    let mut key: felt252 = 0;
    let mut unit: felt252 = 1;
    // A name's last byte is the word's lowest: walk from it, up to the highest non-zero byte
    while low != 0 || high != 0 {
        let byte = if length < 16 {
            let (rest, b) = DivRem::div_rem(low, BYTE);
            low = rest;
            b
        } else {
            let (rest, b) = DivRem::div_rem(high, BYTE);
            high = rest;
            b
        };
        let lower = if byte >= 'A' && byte <= 'Z' {
            byte + 32
        } else {
            byte
        };
        if byte == ' ' {
            if length == 0 || previous == ' ' {
                spaced = true;
            }
        } else if !((lower >= 'a' && lower <= 'z') || (byte >= '0' && byte <= '9')) {
            bad = true;
        }
        key += lower.into() * unit;
        unit *= 256;
        previous = byte;
        length += 1;
    }
    // The first byte of the name is the last one read
    if previous == ' ' {
        spaced = true;
    }
    if length < NAME_MIN || length > NAME_MAX {
        return (NAME_LENGTH, 0);
    }
    if bad {
        return (NAME_CHARS, 0);
    }
    if spaced {
        return (NAME_NOT_NORMAL, 0);
    }
    (OK, key)
}

// Settings (`guildSettingsInvalid`, the description off chain)

/// An emblem's bytes, low first: the icon, the shield's two colours, the charge's colour.
pub fn emblem_valid(emblem: u32) -> bool {
    let icon = emblem & 0xff;
    let primary = (emblem / 0x100) & 0xff;
    let secondary = (emblem / 0x10000) & 0xff;
    let charge = emblem / 0x1000000;
    icon < EMBLEM_ICONS
        && primary < EMBLEM_COLOURS
        && secondary < EMBLEM_COLOURS
        && charge < EMBLEM_COLOURS
}

pub fn settings_refusal(emblem: u32, join_type: u8, min_level: u16, min_crowns: u32) -> u8 {
    if !emblem_valid(emblem) {
        return EMBLEM;
    }
    if join_type < OPEN || join_type > INVITE {
        return JOIN_TYPE;
    }
    if min_level > MAX_LEVEL_REQUIRED || min_crowns > MAX_CROWNS_REQUIRED {
        return REQUIREMENTS;
    }
    OK
}

/// `createGuildRefusal`, the name and the settings apart: in a guild, the level, one a day
/// (`last_created_at` 0: never).
pub fn create_refusal(in_guild: bool, level: u16, last_created_at: u64, now: u64) -> u8 {
    if in_guild {
        return IN_GUILD;
    }
    if level < CREATE_MIN_LEVEL {
        return LEVEL_LOW;
    }
    if last_created_at != 0 && now < last_created_at + CREATE_COOLDOWN_S {
        return CREATE_TOO_SOON;
    }
    OK
}

/// `editSettingsRefusal`, the settings apart.
pub fn edit_settings_refusal(actor: u8) -> u8 {
    if actor < RIGHT_SETTINGS {
        return RANK;
    }
    OK
}

// Joining

/// `guildFull`.
#[inline(always)]
pub fn full(members: u8) -> bool {
    members >= MAX_MEMBERS
}

/// Whether a guild's requirements need the player's level, or their crowns: a level of 1 or less
/// is everyone's, so it needs no read.
#[inline(always)]
pub fn needs_level(min_level: u16) -> bool {
    min_level > 1
}

#[inline(always)]
pub fn needs_crowns(min_crowns: u32) -> bool {
    min_crowns > 0
}

/// `requirementsUnmet`.
pub fn requirements_unmet(level: u16, crowns: u32, min_level: u16, min_crowns: u32) -> u8 {
    if level < min_level {
        return LEVEL_LOW;
    }
    if crowns < min_crowns {
        return CROWNS_LOW;
    }
    OK
}

/// `joinRefusal`, the requirements apart (the contract reads the level and the crowns only when
/// this passes, then checks `requirements_unmet`). `player_guild` 0: none.
pub fn join_refusal(player_guild: u32, guild_id: u32, join_type: u8, members: u8) -> u8 {
    if player_guild != 0 {
        return if player_guild == guild_id {
            MEMBER_ALREADY
        } else {
            IN_GUILD
        };
    }
    if join_type == REQUEST {
        return BY_REQUEST;
    }
    if join_type == INVITE {
        return INVITE_ONLY;
    }
    if full(members) {
        return FULL;
    }
    OK
}

/// `acceptRequestRefusal`.
pub fn accept_request_refusal(actor: u8, members: u8, applicant_in_guild: bool) -> u8 {
    if actor < RIGHT_ANSWER {
        return RANK;
    }
    if applicant_in_guild {
        return IN_GUILD;
    }
    if full(members) {
        return FULL;
    }
    OK
}

/// `inviteRefusal`, the blocks and the open invitations off chain: checked when the invitee
/// redeems it, against the inviter's rank then.
pub fn invite_refusal(actor: u8, target_in_guild: bool, members: u8) -> u8 {
    if actor < RIGHT_INVITE {
        return RANK;
    }
    if target_in_guild {
        return MEMBER_ALREADY;
    }
    if full(members) {
        return FULL;
    }
    OK
}

/// `acceptInvitationRefusal`, the invitee leaving their guild in the same call (`leaving`
/// confirmed): `expired` is the signed message's (`SignedComponent`), `rank` and `own` the
/// invitee's rank and their guild's members when `in_guild`.
pub fn accept_invitation_refusal(
    expired: bool, members: u8, in_guild: bool, rank: u8, own: u8,
) -> u8 {
    if expired {
        return INVITE_EXPIRED;
    }
    if in_guild {
        let refused = leave_refusal(rank, own);
        if refused != OK {
            return refused;
        }
    }
    if full(members) {
        return FULL;
    }
    OK
}

// Acting on members

/// `kickRefusal` (the reason off chain): `last_kick` 0: never.
pub fn kick_refusal(same: bool, actor: u8, last_kick: u64, target: u8, now: u64) -> u8 {
    if same {
        return SELF;
    }
    if actor < RIGHT_KICK {
        return RANK;
    }
    if actor <= target {
        return RANK_NOT_ABOVE;
    }
    if actor < LEADER && last_kick != 0 && now < last_kick + KICK_COOLDOWN_S {
        return KICK_COOLDOWN;
    }
    OK
}

/// `promoteRefusal`: one rank up, under the actor's and under Leader.
pub fn promote_refusal(same: bool, actor: u8, target: u8) -> u8 {
    if same {
        return SELF;
    }
    if actor < RIGHT_PROMOTE {
        return RANK;
    }
    if actor <= target {
        return RANK_NOT_ABOVE;
    }
    let next = target + 1;
    if next >= LEADER || actor <= next {
        return TOP_RANK;
    }
    OK
}

/// `demoteRefusal`: one rank down, to Recruit at the lowest.
pub fn demote_refusal(same: bool, actor: u8, target: u8) -> u8 {
    if same {
        return SELF;
    }
    if actor < RIGHT_PROMOTE {
        return RANK;
    }
    if actor <= target {
        return RANK_NOT_ABOVE;
    }
    if target == RECRUIT {
        return BOTTOM_RANK;
    }
    OK
}

/// `makeLeaderRefusal`.
pub fn make_leader_refusal(same: bool, actor: u8) -> u8 {
    if same {
        return SELF;
    }
    if actor < LEADER {
        return RANK;
    }
    OK
}

/// `leaveRefusal`: the leader only when alone (`members`, the leader included).
pub fn leave_refusal(rank: u8, members: u8) -> u8 {
    if rank >= LEADER && members > 1 {
        return LEADER_MUST_TRANSFER;
    }
    OK
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_name_check_keys_and_spaces() {
        assert_eq!(name_check('Iron Quay'), (OK, 'iron quay'));
        assert_eq!(name_check('A1 B2 C3'), (OK, 'a1 b2 c3'));
        assert_eq!(name_check(' Iron'), (NAME_NOT_NORMAL, 0));
        assert_eq!(name_check('Iron '), (NAME_NOT_NORMAL, 0));
        assert_eq!(name_check('Iron  Quay'), (NAME_NOT_NORMAL, 0));
        assert_eq!(name_check('Ab'), (NAME_LENGTH, 0));
        assert_eq!(name_check(0), (NAME_LENGTH, 0));
        assert_eq!(name_check('Abcdefghijklmnopqrstu'), (NAME_LENGTH, 0));
        assert_eq!(name_check('Abcdefghijklmnopqrst'), (OK, 'abcdefghijklmnopqrst'));
        // A zero byte inside the name is a character, and refused
        assert_eq!(name_check('Ab\x00c'), (NAME_CHARS, 0));
    }

    #[test]
    fn test_emblem_bytes() {
        assert!(emblem_valid(0));
        assert!(emblem_valid(0x11111117));
        assert!(!emblem_valid(0x18));
        assert!(!emblem_valid(0x12000000));
    }
}
