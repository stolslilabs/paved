//! The guilds' slots (#1195, C3; `docs/architecture/social.md`, section 3.3 as built): a guild in
//! one felt (`Guild`), a player's membership in one felt (`Member`), each read once and written
//! once by an entry point (`docs/architecture/contracts-v2.md`, gas rule 1). No list is stored:
//! the members, the log, the search and the ranking are the indexer's, from the events.

use paved::helpers::packing::{MASK_16, MASK_32, MASK_8, halves, word};
use super::rules::{LEADER, RECRUIT};

/// A mask of 48 bits: the times, in seconds.
const MASK_48: u128 = 0xffffffffffff;

/// A guild: its members by rank under Leader (`ranks`, a byte each, Recruit in the low byte), how
/// players join (`join_type`, 1 Open, 2 By request, 3 Invite only) and the requirements; its
/// emblem's four bytes (`rules::emblem_valid`); when it was created; the day the leader was last
/// seen (`leader_seen`, a day number: their check-in and each of their writes); when a rotation
/// was claimed (`rotation_at`, 0: none open). `live` false: no guild (never created, or
/// disbanded).
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Guild {
    pub live: bool,
    pub ranks: u32,
    pub join_type: u8,
    pub min_level: u16,
    pub min_crowns: u32,
    pub emblem: u32,
    pub created_at: u64,
    pub leader_seen: u32,
    pub rotation_at: u64,
}

/// A player's membership: their guild (0: none), their rank there (`rules::RECRUIT` to
/// `rules::LEADER`), the nonce of their signed requests and invitations (raised by every change of
/// membership and by `cancel_signed`), when they joined, when they last kicked a member and when
/// they last created a guild (0: never). Kept when they leave (guild 0): its nonce and its times
/// must survive.
#[derive(Copy, Drop, Serde, Debug, PartialEq, Default)]
pub struct Member {
    pub guild: u32,
    pub rank: u8,
    pub nonce: u32,
    pub joined_at: u64,
    pub last_kick_at: u64,
    pub last_created_at: u64,
}

#[generate_trait]
pub impl GuildImpl of GuildTrait {
    /// The members, the leader included.
    fn members(self: @Guild) -> u8 {
        if !*self.live {
            return 0;
        }
        let r = *self.ranks;
        let sum = (r & 0xff) + ((r / 0x100) & 0xff) + ((r / 0x10000) & 0xff) + (r / 0x1000000);
        (sum + 1).try_into().unwrap()
    }

    /// The members of `rank` (under Leader).
    fn count(self: @Guild, rank: u8) -> u8 {
        let r = *self.ranks;
        let c = match rank {
            0 => r & 0xff,
            1 => (r / 0x100) & 0xff,
            2 => (r / 0x10000) & 0xff,
            3 => r / 0x1000000,
            _ => 1,
        };
        c.try_into().unwrap()
    }

    /// One more member of `rank` (under Leader; the leader is not counted).
    fn add(ref self: Guild, rank: u8) {
        if rank < LEADER {
            self.ranks += unit(rank);
        }
    }

    /// One member of `rank` less.
    fn remove(ref self: Guild, rank: u8) {
        if rank < LEADER {
            self.ranks -= unit(rank);
        }
    }

    /// The highest rank under Leader with a member, or `LEADER` when the leader is alone.
    fn top_rank(self: @Guild) -> u8 {
        let r = *self.ranks;
        if r >= 0x1000000 {
            3
        } else if r >= 0x10000 {
            2
        } else if r >= 0x100 {
            1
        } else if r != 0 {
            RECRUIT
        } else {
            LEADER
        }
    }
}

/// The step of `rank`'s count in `ranks`.
#[inline(always)]
fn unit(rank: u8) -> u32 {
    match rank {
        0 => 1,
        1 => 0x100,
        2 => 0x10000,
        _ => 0x1000000,
    }
}

/// Layout, low half: `ranks` [0, 32) · `join_type` [32, 40) · `min_level` [40, 56) ·
/// `min_crowns` [56, 88) · `emblem` [88, 120) · `live` [120, 128); high half: `created_at`
/// [0, 48) · `leader_seen` [48, 80) · `rotation_at` [80, 128), a time under 2^40 so the felt
/// holds it (`word`).
pub impl GuildPacking of starknet::storage_access::StorePacking<Guild, felt252> {
    fn pack(value: Guild) -> felt252 {
        let live: u128 = if value.live {
            1
        } else {
            0
        };
        let low = value.ranks.into()
            + value.join_type.into() * 0x100000000
            + value.min_level.into() * 0x10000000000
            + value.min_crowns.into() * 0x100000000000000
            + value.emblem.into() * 0x10000000000000000000000
            + live * 0x1000000000000000000000000000000;
        let high = value.created_at.into()
            + value.leader_seen.into() * 0x1000000000000
            + value.rotation_at.into() * 0x100000000000000000000;
        word(low, high)
    }

    fn unpack(value: felt252) -> Guild {
        let (low, high) = halves(value);
        Guild {
            ranks: (low & MASK_32).try_into().unwrap(),
            join_type: ((low / 0x100000000) & MASK_8).try_into().unwrap(),
            min_level: ((low / 0x10000000000) & MASK_16).try_into().unwrap(),
            min_crowns: ((low / 0x100000000000000) & MASK_32).try_into().unwrap(),
            emblem: ((low / 0x10000000000000000000000) & MASK_32).try_into().unwrap(),
            live: low / 0x1000000000000000000000000000000 != 0,
            created_at: (high & MASK_48).try_into().unwrap(),
            leader_seen: ((high / 0x1000000000000) & MASK_32).try_into().unwrap(),
            rotation_at: (high / 0x100000000000000000000).try_into().unwrap(),
        }
    }
}

/// Layout, low half: `guild` [0, 32) · `rank` [32, 40) · `nonce` [40, 72) · `joined_at`
/// [72, 120); high half: `last_kick_at` [0, 48) · `last_created_at` [48, 96).
pub impl MemberPacking of starknet::storage_access::StorePacking<Member, felt252> {
    fn pack(value: Member) -> felt252 {
        let low = value.guild.into()
            + value.rank.into() * 0x100000000
            + value.nonce.into() * 0x10000000000
            + value.joined_at.into() * 0x1000000000000000000;
        let high = value.last_kick_at.into() + value.last_created_at.into() * 0x1000000000000;
        word(low, high)
    }

    fn unpack(value: felt252) -> Member {
        let (low, high) = halves(value);
        Member {
            guild: (low & MASK_32).try_into().unwrap(),
            rank: ((low / 0x100000000) & MASK_8).try_into().unwrap(),
            nonce: ((low / 0x10000000000) & MASK_32).try_into().unwrap(),
            joined_at: (low / 0x1000000000000000000).try_into().unwrap(),
            last_kick_at: (high & MASK_48).try_into().unwrap(),
            last_created_at: (high / 0x1000000000000).try_into().unwrap(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{Guild, GuildPacking, GuildTrait, Member, MemberPacking};

    #[test]
    fn test_guild_round_trip_at_bounds() {
        let g = Guild {
            live: true,
            ranks: 0x31020304,
            join_type: 3,
            min_level: 20,
            min_crowns: 0xffffffff,
            emblem: 0xffffffff,
            created_at: 0xffffffffffff,
            leader_seen: 0xffffffff,
            // A time under 2^40 (the year 36,812) keeps the high half under 2^123
            rotation_at: 0xffffffffff,
        };
        assert_eq!(GuildPacking::unpack(GuildPacking::pack(g)), g);
        assert_eq!(
            GuildPacking::unpack(GuildPacking::pack(Default::default())), Default::default(),
        );
        assert_eq!(g.members(), 0x31 + 2 + 3 + 4 + 1);
        assert_eq!(g.top_rank(), 3);
    }

    #[test]
    fn test_member_round_trip_at_bounds() {
        let m = Member {
            guild: 0xffffffff,
            rank: 4,
            nonce: 0xffffffff,
            joined_at: 0xffffffffffff,
            last_kick_at: 0xffffffffffff,
            last_created_at: 0xffffffffffff,
        };
        assert_eq!(MemberPacking::unpack(MemberPacking::pack(m)), m);
    }

    #[test]
    fn test_counts_by_rank() {
        let mut g: Guild = Default::default();
        g.live = true;
        assert_eq!(g.members(), 1);
        assert_eq!(g.top_rank(), 4);
        g.add(0);
        g.add(2);
        g.add(2);
        g.add(4);
        assert_eq!(g.members(), 4);
        assert_eq!(g.count(2), 2);
        assert_eq!(g.top_rank(), 2);
        g.remove(2);
        g.remove(2);
        assert_eq!(g.top_rank(), 0);
    }
}
