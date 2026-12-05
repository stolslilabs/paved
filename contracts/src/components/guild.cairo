//! Guild component (#1195, C3; `docs/architecture/social.md`, sections 3.3 and 6, as built): the
//! allegiances. Each guild is one felt (`packing::Guild`: its counts by rank, its settings, the
//! leader's last day, an open rotation), each player's membership one felt (`packing::Member`:
//! their guild, rank, nonce and times), and a name index (the lowercased name to the guild). No
//! list is stored: the members, the log, the search and the ranking come from the events, through
//! the indexer.
//!
//! - The rules are game-core's (`social/guild.ts`, five ranks), in `paved::guild::rules`, checked
//! by
//!   the parity fixture; every refusal reverts with `rules::error`.
//! - The player is always the caller.
//! - Join requests and invitations are signed off chain and redeemed in the transaction that
//!   accepts them (`SignedComponent`, a dependency in the same contract): checked against the
//!   joining player's nonce, raised by every change of their membership and by `cancel_signed`.
//! - A guild's requirements read the player's level (`PurseLevel` port) and crowns (`Standing`
//!   port), each only when the guild asks for it, after the checks that need no call.
//! - The leader is the member whose rank is Leader: no slot holds their address. The leader's
//!   check-in, and each write of theirs, marks their day; 35 days without one opens the rotation (a
//!   claim, a 24-hour window to contest it with an earlier-joined heir, then the finish).
//! - It offers `Roster` (`IRoster::member`): a player's guild, rank and joining time in one felt.

use paved::guild::messages::{Invitation, JoinRequest};
use paved::guild::packing::{Guild, Member};
use starknet::ContractAddress;

/// The guilds' entry points.
#[starknet::interface]
pub trait IGuild<TContractState> {
    /// Creates a guild led by the caller: a player in no guild, from level 2, one a day, with a
    /// free name in its normal form (3 to 20 ASCII letters, digits and single spaces) and valid
    /// settings. Returns its id.
    fn create(
        ref self: TContractState,
        name: felt252,
        emblem: u32,
        join_type: u8,
        min_level: u16,
        min_crowns: u32,
    ) -> u32;
    /// The leader changes the emblem, the join type and the requirements.
    fn update_settings(
        ref self: TContractState, emblem: u32, join_type: u8, min_level: u16, min_crowns: u32,
    );
    /// The leader, alone in their guild, disbands it; `name` frees the name (no slot holds it: the
    /// client takes it from the creation's event).
    fn disband(ref self: TContractState, name: felt252);
    /// The caller joins an Open guild, not full, whose requirements they meet.
    fn join(ref self: TContractState, guild_id: u32);
    /// A Veteran or above accepts a player's signed request to join their guild.
    fn accept_request(ref self: TContractState, request: JoinRequest, signature: Span<felt252>);
    /// The invitee accepts a signed invitation of a Member or above, its requirements waived. An
    /// invitee in another guild leaves it in the same call; a leader alone there disbands it
    /// (`old_name` its name; 0 otherwise).
    fn accept_invitation(
        ref self: TContractState,
        invitation: Invitation,
        signature: Span<felt252>,
        old_name: felt252,
    );
    /// Raises the caller's nonce: every request or invitation of theirs not redeemed dies. Returns
    /// the new nonce.
    fn cancel_signed(ref self: TContractState) -> u32;
    /// An Officer or the leader removes a member ranked strictly below; an officer once in 20
    /// minutes.
    fn kick(ref self: TContractState, player: ContractAddress);
    /// One rank up, to a rank under the actor's and under Leader.
    fn promote(ref self: TContractState, player: ContractAddress);
    /// One rank down, to Recruit at the lowest.
    fn demote(ref self: TContractState, player: ContractAddress);
    /// The leader hands the guild to another member and becomes an Officer.
    fn make_leader(ref self: TContractState, player: ContractAddress);
    /// The caller leaves their guild; the leader transfers it first, or disbands it when alone.
    fn leave(ref self: TContractState);
    /// The leader marks their day, and ends a rotation claimed against them.
    fn check_in(ref self: TContractState);
    /// A member claims the rotation of a leader unseen for 35 days, for `heir`, a member of the
    /// highest rank present under Leader. Opens a 24-hour window.
    fn claim_rotation(ref self: TContractState, guild_id: u32, heir: ContractAddress);
    /// Within the window, a member replaces the heir with one of the highest rank present who
    /// joined earlier (or with any such member, when the claimed heir no longer is one).
    fn contest_rotation(ref self: TContractState, guild_id: u32, heir: ContractAddress);
    /// After the window, anyone: the heir becomes leader and `leader` an Officer. Returns false
    /// (and closes the claim) when the heir is no longer a member of the highest rank present.
    fn finish_rotation(ref self: TContractState, guild_id: u32, leader: ContractAddress) -> bool;
    /// A guild's felt (`live` false: none).
    fn guild(self: @TContractState, guild_id: u32) -> Guild;
    /// A player's membership felt (guild 0: none).
    fn membership(self: @TContractState, player: ContractAddress) -> Member;
    /// The guild a name names, whatever its case (0: none, or not a valid name).
    fn guild_of_name(self: @TContractState, name: felt252) -> u32;
    /// The guilds created: the last id.
    fn guild_count(self: @TContractState) -> u32;
    /// A guild's open rotation: its heir and when it was claimed (0: none).
    fn rotation(self: @TContractState, guild_id: u32) -> (ContractAddress, u64);
}

/// How a member joined (`MemberJoined::via`).
pub const VIA_OPEN: u8 = 1;
pub const VIA_REQUEST: u8 = 2;
pub const VIA_INVITATION: u8 = 3;
/// Why the leader changed (`LeaderChanged::cause`).
pub const CAUSE_TRANSFER: u8 = 1;
pub const CAUSE_ROTATION: u8 = 2;

pub mod errors {
    pub const NOT_THE_INVITEE: felt252 = 'Guild: not the invitee';
    pub const WINDOW_CLOSED: felt252 = 'Guild: window closed';
}

#[starknet::component]
pub mod GuildComponent {
    use core::num::traits::Zero;
    use paved::components::signed::SignedComponent;
    use paved::components::signed::SignedComponent::InternalTrait as SignedTrait;
    use paved::guild::messages::{DOMAIN, Invitation, JoinRequest, invitation_hash, request_hash};
    use paved::guild::packing::{Guild, GuildTrait, Member};
    use paved::guild::rules::{
        DAY_S, DISBAND_INSTEAD, IN_GUILD, LEADER, LEADER_ACTIVE, LEADER_IDLE_DAYS,
        LEADER_MUST_TRANSFER, NOT_FOUND, NOT_IN_GUILD, NOT_THE_HEIR, NOT_THE_LEADER, NOT_THE_NAME,
        NO_ROTATION, OFFICER, OK, RANK, RECRUIT, ROTATION_OPEN, ROTATION_WINDOW_S, SIGNED_TTL_S,
        accept_invitation_refusal, accept_request_refusal, check, create_refusal, demote_refusal,
        edit_settings_refusal, invite_refusal, join_refusal, kick_refusal, make_leader_refusal,
        name_check, needs_crowns, needs_level, promote_refusal, requirements_unmet,
        settings_refusal,
    };
    use paved::ports::purse::PurseLevelPort;
    use paved::ports::roster::{IRoster, pack as pack_roster};
    use paved::ports::standing::StandingPort;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, get_block_timestamp, get_caller_address, get_contract_address};
    use super::{
        CAUSE_ROTATION, CAUSE_TRANSFER, IGuild, VIA_INVITATION, VIA_OPEN, VIA_REQUEST, errors,
    };

    #[storage]
    pub struct Storage {
        /// Each guild (`Guild`), by id from 1.
        pub guild_guilds: Map<u32, Guild>,
        /// Each player's membership (`Member`).
        pub guild_members: Map<ContractAddress, Member>,
        /// The name index: a lowercased name to its guild (0: free).
        pub guild_names: Map<felt252, u32>,
        /// The last guild id given.
        pub guild_count: u32,
        /// The heir of a guild's open rotation (the claim's time is the guild's `rotation_at`).
        pub guild_heirs: Map<u32, ContractAddress>,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        GuildCreated: GuildCreated,
        GuildSettingsChanged: GuildSettingsChanged,
        GuildDisbanded: GuildDisbanded,
        MemberJoined: MemberJoined,
        MemberLeft: MemberLeft,
        MemberKicked: MemberKicked,
        RankChanged: RankChanged,
        LeaderChanged: LeaderChanged,
        RotationClaimed: RotationClaimed,
        RotationCancelled: RotationCancelled,
        NonceRaised: NonceRaised,
    }

    /// A guild created by `leader`, its name as sent (its normal form).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct GuildCreated {
        #[key]
        pub guild_id: u32,
        pub leader: ContractAddress,
        pub name: felt252,
        pub emblem: u32,
        pub join_type: u8,
        pub min_level: u16,
        pub min_crowns: u32,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct GuildSettingsChanged {
        #[key]
        pub guild_id: u32,
        pub emblem: u32,
        pub join_type: u8,
        pub min_level: u16,
        pub min_crowns: u32,
    }

    /// A guild disbanded: its name is free.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct GuildDisbanded {
        #[key]
        pub guild_id: u32,
    }

    /// `player` joined as a Recruit, `via` an Open join (`by` themself), a request (`by` who
    /// accepted it) or an invitation (`by` the inviter).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct MemberJoined {
        #[key]
        pub guild_id: u32,
        pub player: ContractAddress,
        pub via: u8,
        pub by: ContractAddress,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct MemberLeft {
        #[key]
        pub guild_id: u32,
        pub player: ContractAddress,
    }

    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct MemberKicked {
        #[key]
        pub guild_id: u32,
        pub player: ContractAddress,
        pub by: ContractAddress,
    }

    /// `player`'s new `rank`, a promotion or a demotion by `by`.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct RankChanged {
        #[key]
        pub guild_id: u32,
        pub player: ContractAddress,
        pub rank: u8,
        pub by: ContractAddress,
    }

    /// The leader changed: `from` is an Officer now (`cause` 1 a transfer, 2 a rotation).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct LeaderChanged {
        #[key]
        pub guild_id: u32,
        pub from: ContractAddress,
        pub to: ContractAddress,
        pub cause: u8,
    }

    /// A rotation claimed, or contested, for `heir`.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct RotationClaimed {
        #[key]
        pub guild_id: u32,
        pub heir: ContractAddress,
        pub by: ContractAddress,
    }

    /// A rotation closed without a change: the leader was seen, or its heir no longer qualified.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct RotationCancelled {
        #[key]
        pub guild_id: u32,
    }

    /// `cancel_signed`: the player's nonce now. A change of membership raises it too, with no event
    /// of its own (the membership's event says it).
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct NonceRaised {
        #[key]
        pub player: ContractAddress,
        pub nonce: u32,
    }

    #[embeddable_as(GuildImpl)]
    impl Guilds<
        TContractState,
        +HasComponent<TContractState>,
        impl Signed: SignedComponent::HasComponent<TContractState>,
        impl Level: PurseLevelPort<TContractState>,
        impl Standing: StandingPort<TContractState>,
        +Drop<TContractState>,
    > of IGuild<ComponentState<TContractState>> {
        fn create(
            ref self: ComponentState<TContractState>,
            name: felt252,
            emblem: u32,
            join_type: u8,
            min_level: u16,
            min_crowns: u32,
        ) -> u32 {
            let caller = get_caller_address();
            let now = get_block_timestamp();
            let mut member = self.guild_members.read(caller);
            if member.guild != 0 {
                check(IN_GUILD);
            }
            let level = Level::level(self.get_contract(), caller);
            check(create_refusal(false, level, member.last_created_at, now));
            let (code, key) = name_check(name);
            check(code);
            if self.guild_names.read(key) != 0 {
                check(paved::guild::rules::NAME_TAKEN);
            }
            check(settings_refusal(emblem, join_type, min_level, min_crowns));
            let guild_id = self.guild_count.read() + 1;
            self.guild_count.write(guild_id);
            self
                .guild_guilds
                .write(
                    guild_id,
                    Guild {
                        live: true,
                        ranks: 0,
                        join_type,
                        min_level,
                        min_crowns,
                        emblem,
                        created_at: now,
                        leader_seen: day_of(now),
                        rotation_at: 0,
                    },
                );
            self.guild_names.write(key, guild_id);
            member.guild = guild_id;
            member.rank = LEADER;
            member.nonce += 1;
            member.joined_at = now;
            member.last_created_at = now;
            self.guild_members.write(caller, member);
            self
                .emit(
                    GuildCreated {
                        guild_id, leader: caller, name, emblem, join_type, min_level, min_crowns,
                    },
                );
            guild_id
        }

        fn update_settings(
            ref self: ComponentState<TContractState>,
            emblem: u32,
            join_type: u8,
            min_level: u16,
            min_crowns: u32,
        ) {
            let member = self.guild_members.read(get_caller_address());
            let guild_id = member.guild;
            if guild_id == 0 {
                check(NOT_IN_GUILD);
            }
            check(edit_settings_refusal(member.rank));
            check(settings_refusal(emblem, join_type, min_level, min_crowns));
            let mut guild = self.guild_guilds.read(guild_id);
            guild.emblem = emblem;
            guild.join_type = join_type;
            guild.min_level = min_level;
            guild.min_crowns = min_crowns;
            self.seen(guild_id, ref guild);
            self.guild_guilds.write(guild_id, guild);
            self.emit(GuildSettingsChanged { guild_id, emblem, join_type, min_level, min_crowns });
        }

        fn disband(ref self: ComponentState<TContractState>, name: felt252) {
            let caller = get_caller_address();
            let mut member = self.guild_members.read(caller);
            let guild_id = member.guild;
            if guild_id == 0 {
                check(NOT_IN_GUILD);
            }
            if member.rank < LEADER {
                check(RANK);
            }
            let guild = self.guild_guilds.read(guild_id);
            if guild.members() > 1 {
                check(LEADER_MUST_TRANSFER);
            }
            self.free(guild_id, name);
            member.guild = 0;
            member.rank = RECRUIT;
            member.nonce += 1;
            self.guild_members.write(caller, member);
        }

        fn join(ref self: ComponentState<TContractState>, guild_id: u32) {
            let caller = get_caller_address();
            let mut member = self.guild_members.read(caller);
            let mut guild = self.live(guild_id);
            check(join_refusal(member.guild, guild_id, guild.join_type, guild.members()));
            self.check_requirements(caller, @guild);
            guild.add(RECRUIT);
            self.guild_guilds.write(guild_id, guild);
            self.enter(caller, ref member, guild_id);
            self.emit(MemberJoined { guild_id, player: caller, via: VIA_OPEN, by: caller });
        }

        fn accept_request(
            ref self: ComponentState<TContractState>,
            request: JoinRequest,
            signature: Span<felt252>,
        ) {
            let caller = get_caller_address();
            let guild_id = request.guild_id;
            let actor = self.guild_members.read(caller);
            if actor.guild != guild_id || guild_id == 0 {
                check(NOT_IN_GUILD);
            }
            let mut guild = self.live(guild_id);
            let mut member = self.guild_members.read(request.player);
            let signed = get_dep_component!(@self, Signed);
            signed.check_terms(request.nonce, member.nonce, request.expiry, SIGNED_TTL_S);
            check(accept_request_refusal(actor.rank, guild.members(), member.guild != 0));
            self.check_requirements(request.player, @guild);
            guild.add(RECRUIT);
            if actor.rank == LEADER {
                self.seen(guild_id, ref guild);
            }
            self.guild_guilds.write(guild_id, guild);
            self.enter(request.player, ref member, guild_id);
            self
                .emit(
                    MemberJoined { guild_id, player: request.player, via: VIA_REQUEST, by: caller },
                );
            // Last: the signer's account is called once every slot is written, so a call back
            // into the Guild reads the new state and nothing stale is written after it
            get_dep_component!(@self, Signed)
                .check_signature(
                    DOMAIN,
                    request.player,
                    request_hash(get_contract_address(), @request),
                    signature,
                );
        }

        fn accept_invitation(
            ref self: ComponentState<TContractState>,
            invitation: Invitation,
            signature: Span<felt252>,
            old_name: felt252,
        ) {
            let caller = get_caller_address();
            assert(invitation.invitee == caller, errors::NOT_THE_INVITEE);
            let guild_id = invitation.guild_id;
            let mut member = self.guild_members.read(caller);
            let signed = get_dep_component!(@self, Signed);
            signed.check_terms(invitation.nonce, member.nonce, invitation.expiry, SIGNED_TTL_S);
            let mut guild = self.live(guild_id);
            let inviter = self.guild_members.read(invitation.inviter);
            if inviter.guild != guild_id {
                check(NOT_IN_GUILD);
            }
            check(invite_refusal(inviter.rank, member.guild == guild_id, guild.members()));
            let old = member.guild;
            let mut own: Guild = Default::default();
            if old != 0 {
                own = self.guild_guilds.read(old);
            }
            check(
                accept_invitation_refusal(
                    false, guild.members(), old != 0, member.rank, own.members(),
                ),
            );
            // Out of the old guild: a leader there is alone (checked above), and disbands it
            if old != 0 {
                if member.rank == LEADER {
                    self.free(old, old_name);
                } else {
                    own.remove(member.rank);
                    self.guild_guilds.write(old, own);
                    self.emit(MemberLeft { guild_id: old, player: caller });
                }
            }
            guild.add(RECRUIT);
            self.guild_guilds.write(guild_id, guild);
            self.enter(caller, ref member, guild_id);
            self
                .emit(
                    MemberJoined {
                        guild_id, player: caller, via: VIA_INVITATION, by: invitation.inviter,
                    },
                );
            // Last, as in `accept_request`
            get_dep_component!(@self, Signed)
                .check_signature(
                    DOMAIN,
                    invitation.inviter,
                    invitation_hash(get_contract_address(), @invitation),
                    signature,
                );
        }

        fn cancel_signed(ref self: ComponentState<TContractState>) -> u32 {
            let caller = get_caller_address();
            let mut member = self.guild_members.read(caller);
            member.nonce += 1;
            self.guild_members.write(caller, member);
            self.emit(NonceRaised { player: caller, nonce: member.nonce });
            member.nonce
        }

        fn kick(ref self: ComponentState<TContractState>, player: ContractAddress) {
            let caller = get_caller_address();
            let now = get_block_timestamp();
            let (mut actor, mut target, same) = self.pair(caller, player);
            check(kick_refusal(same, actor.rank, actor.last_kick_at, target.rank, now));
            let guild_id = actor.guild;
            let mut guild = self.guild_guilds.read(guild_id);
            guild.remove(target.rank);
            if actor.rank == LEADER {
                self.seen(guild_id, ref guild);
            } else {
                actor.last_kick_at = now;
                self.guild_members.write(caller, actor);
            }
            self.guild_guilds.write(guild_id, guild);
            target.guild = 0;
            target.rank = RECRUIT;
            target.nonce += 1;
            self.guild_members.write(player, target);
            self.emit(MemberKicked { guild_id, player, by: caller });
        }

        fn promote(ref self: ComponentState<TContractState>, player: ContractAddress) {
            let (actor, target, same) = self.pair(get_caller_address(), player);
            check(promote_refusal(same, actor.rank, target.rank));
            self.rerank(player, actor, target, target.rank + 1);
        }

        fn demote(ref self: ComponentState<TContractState>, player: ContractAddress) {
            let (actor, target, same) = self.pair(get_caller_address(), player);
            check(demote_refusal(same, actor.rank, target.rank));
            self.rerank(player, actor, target, target.rank - 1);
        }

        fn make_leader(ref self: ComponentState<TContractState>, player: ContractAddress) {
            let caller = get_caller_address();
            let (mut actor, mut target, same) = self.pair(caller, player);
            check(make_leader_refusal(same, actor.rank));
            let guild_id = actor.guild;
            let mut guild = self.guild_guilds.read(guild_id);
            guild.remove(target.rank);
            guild.add(OFFICER);
            self.seen(guild_id, ref guild);
            self.guild_guilds.write(guild_id, guild);
            actor.rank = OFFICER;
            target.rank = LEADER;
            self.guild_members.write(caller, actor);
            self.guild_members.write(player, target);
            self.emit(LeaderChanged { guild_id, from: caller, to: player, cause: CAUSE_TRANSFER });
        }

        fn leave(ref self: ComponentState<TContractState>) {
            let caller = get_caller_address();
            let mut member = self.guild_members.read(caller);
            let guild_id = member.guild;
            if guild_id == 0 {
                check(NOT_IN_GUILD);
            }
            let mut guild = self.guild_guilds.read(guild_id);
            if member.rank == LEADER {
                check(if guild.members() > 1 {
                    LEADER_MUST_TRANSFER
                } else {
                    DISBAND_INSTEAD
                });
            }
            guild.remove(member.rank);
            self.guild_guilds.write(guild_id, guild);
            member.guild = 0;
            member.rank = RECRUIT;
            member.nonce += 1;
            self.guild_members.write(caller, member);
            self.emit(MemberLeft { guild_id, player: caller });
        }

        fn check_in(ref self: ComponentState<TContractState>) {
            let member = self.guild_members.read(get_caller_address());
            if member.guild == 0 || member.rank != LEADER {
                check(NOT_THE_LEADER);
            }
            let mut guild = self.guild_guilds.read(member.guild);
            // Seen today and no claim open: nothing to write
            if guild.leader_seen == day_of(get_block_timestamp()) && guild.rotation_at == 0 {
                return;
            }
            self.seen(member.guild, ref guild);
            self.guild_guilds.write(member.guild, guild);
        }

        fn claim_rotation(
            ref self: ComponentState<TContractState>, guild_id: u32, heir: ContractAddress,
        ) {
            let caller = get_caller_address();
            self.assert_member(caller, guild_id);
            let mut guild = self.guild_guilds.read(guild_id);
            let now = get_block_timestamp();
            if guild.rotation_at != 0 {
                check(ROTATION_OPEN);
            }
            if day_of(now) < guild.leader_seen + LEADER_IDLE_DAYS {
                check(LEADER_ACTIVE);
            }
            if !is_heir(guild_id, @guild, @self.guild_members.read(heir)) {
                check(NOT_THE_HEIR);
            }
            guild.rotation_at = now;
            self.guild_guilds.write(guild_id, guild);
            self.guild_heirs.write(guild_id, heir);
            self.emit(RotationClaimed { guild_id, heir, by: caller });
        }

        fn contest_rotation(
            ref self: ComponentState<TContractState>, guild_id: u32, heir: ContractAddress,
        ) {
            let caller = get_caller_address();
            self.assert_member(caller, guild_id);
            let guild = self.guild_guilds.read(guild_id);
            if guild.rotation_at == 0 {
                check(NO_ROTATION);
            }
            assert(
                get_block_timestamp() < guild.rotation_at + ROTATION_WINDOW_S,
                errors::WINDOW_CLOSED,
            );
            let proposed = self.guild_members.read(heir);
            if !is_heir(guild_id, @guild, @proposed) {
                check(NOT_THE_HEIR);
            }
            let claimed = self.guild_members.read(self.guild_heirs.read(guild_id));
            if is_heir(guild_id, @guild, @claimed) && proposed.joined_at >= claimed.joined_at {
                check(NOT_THE_HEIR);
            }
            self.guild_heirs.write(guild_id, heir);
            self.emit(RotationClaimed { guild_id, heir, by: caller });
        }

        fn finish_rotation(
            ref self: ComponentState<TContractState>, guild_id: u32, leader: ContractAddress,
        ) -> bool {
            let mut guild = self.guild_guilds.read(guild_id);
            if guild.rotation_at == 0 {
                check(NO_ROTATION);
            }
            let now = get_block_timestamp();
            if now < guild.rotation_at + ROTATION_WINDOW_S {
                check(ROTATION_OPEN);
            }
            let mut old = self.guild_members.read(leader);
            if old.guild != guild_id || old.rank != LEADER {
                check(NOT_THE_LEADER);
            }
            let heir = self.guild_heirs.read(guild_id);
            guild.rotation_at = 0;
            let mut next = self.guild_members.read(heir);
            if !is_heir(guild_id, @guild, @next) {
                self.guild_guilds.write(guild_id, guild);
                self.emit(RotationCancelled { guild_id });
                return false;
            }
            guild.remove(next.rank);
            guild.add(OFFICER);
            guild.leader_seen = day_of(now);
            self.guild_guilds.write(guild_id, guild);
            old.rank = OFFICER;
            next.rank = LEADER;
            self.guild_members.write(leader, old);
            self.guild_members.write(heir, next);
            self.emit(LeaderChanged { guild_id, from: leader, to: heir, cause: CAUSE_ROTATION });
            true
        }

        fn guild(self: @ComponentState<TContractState>, guild_id: u32) -> Guild {
            self.guild_guilds.read(guild_id)
        }

        fn membership(self: @ComponentState<TContractState>, player: ContractAddress) -> Member {
            self.guild_members.read(player)
        }

        fn guild_of_name(self: @ComponentState<TContractState>, name: felt252) -> u32 {
            let (code, key) = name_check(name);
            if code != OK {
                return 0;
            }
            self.guild_names.read(key)
        }

        fn guild_count(self: @ComponentState<TContractState>) -> u32 {
            self.guild_count.read()
        }

        fn rotation(
            self: @ComponentState<TContractState>, guild_id: u32,
        ) -> (ContractAddress, u64) {
            let at = self.guild_guilds.read(guild_id).rotation_at;
            if at == 0 {
                return (Zero::zero(), 0);
            }
            (self.guild_heirs.read(guild_id), at)
        }
    }

    #[embeddable_as(RosterImpl)]
    impl Roster<
        TContractState, +HasComponent<TContractState>, +Drop<TContractState>,
    > of IRoster<ComponentState<TContractState>> {
        fn member(self: @ComponentState<TContractState>, player: ContractAddress) -> felt252 {
            self.roster(player)
        }
    }

    #[generate_trait]
    impl RequirementsImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Level: PurseLevelPort<TContractState>,
        impl Standing: StandingPort<TContractState>,
        +Drop<TContractState>,
    > of RequirementsTrait<TContractState> {
        /// Reverts unless `player` meets `guild`'s requirements: each read only when asked for.
        fn check_requirements(
            self: @ComponentState<TContractState>, player: ContractAddress, guild: @Guild,
        ) {
            let min_level = *guild.min_level;
            let min_crowns = *guild.min_crowns;
            let level = if needs_level(min_level) {
                Level::level(self.get_contract(), player)
            } else {
                min_level
            };
            let crowns = if needs_crowns(min_crowns) {
                Standing::crowns(self.get_contract(), player)
            } else {
                0
            };
            check(requirements_unmet(level, crowns, min_level, min_crowns));
        }
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState, +HasComponent<TContractState>, +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// `Roster`'s felt of `player`: the local side of the port.
        fn roster(self: @ComponentState<TContractState>, player: ContractAddress) -> felt252 {
            let member = self.guild_members.read(player);
            if member.guild == 0 {
                return 0;
            }
            pack_roster(member.guild, member.rank, member.joined_at)
        }

        /// The guild `guild_id`, which must exist.
        fn live(self: @ComponentState<TContractState>, guild_id: u32) -> Guild {
            let guild = self.guild_guilds.read(guild_id);
            if !guild.live {
                check(NOT_FOUND);
            }
            guild
        }

        /// `player` enters `guild_id` as a Recruit: one write of their felt, their nonce raised.
        fn enter(
            ref self: ComponentState<TContractState>,
            player: ContractAddress,
            ref member: Member,
            guild_id: u32,
        ) {
            member.guild = guild_id;
            member.rank = RECRUIT;
            member.nonce += 1;
            member.joined_at = get_block_timestamp();
            self.guild_members.write(player, member);
        }

        /// Frees `guild_id`'s name (`name`, checked against the index) and its felt.
        fn free(ref self: ComponentState<TContractState>, guild_id: u32, name: felt252) {
            let (code, key) = name_check(name);
            if code != OK || self.guild_names.read(key) != guild_id {
                check(NOT_THE_NAME);
            }
            self.guild_names.write(key, 0);
            self.guild_guilds.write(guild_id, Default::default());
            self.emit(GuildDisbanded { guild_id });
        }

        /// The leader seen today: their day marked, a rotation claimed against them closed.
        fn seen(ref self: ComponentState<TContractState>, guild_id: u32, ref guild: Guild) {
            guild.leader_seen = day_of(get_block_timestamp());
            if guild.rotation_at != 0 {
                guild.rotation_at = 0;
                self.emit(RotationCancelled { guild_id });
            }
        }

        /// The caller's and `player`'s memberships, and whether they are one: the caller in a
        /// guild, `player` in the same one.
        fn pair(
            self: @ComponentState<TContractState>, caller: ContractAddress, player: ContractAddress,
        ) -> (Member, Member, bool) {
            let actor = self.guild_members.read(caller);
            if actor.guild == 0 {
                check(NOT_IN_GUILD);
            }
            if player == caller {
                return (actor, actor, true);
            }
            let target = self.guild_members.read(player);
            if target.guild != actor.guild {
                check(NOT_IN_GUILD);
            }
            (actor, target, false)
        }

        /// `target`'s new `rank`, by `actor`.
        fn rerank(
            ref self: ComponentState<TContractState>,
            player: ContractAddress,
            actor: Member,
            mut target: Member,
            rank: u8,
        ) {
            let guild_id = actor.guild;
            let mut guild = self.guild_guilds.read(guild_id);
            guild.remove(target.rank);
            guild.add(rank);
            if actor.rank == LEADER {
                self.seen(guild_id, ref guild);
            }
            self.guild_guilds.write(guild_id, guild);
            target.rank = rank;
            self.guild_members.write(player, target);
            self.emit(RankChanged { guild_id, player, rank, by: get_caller_address() });
        }

        fn assert_member(
            self: @ComponentState<TContractState>, player: ContractAddress, guild_id: u32,
        ) {
            if guild_id == 0 || self.guild_members.read(player).guild != guild_id {
                check(NOT_IN_GUILD);
            }
        }
    }

    /// Whether a member (`member`, their felt) may inherit `guild`: of the highest rank present
    /// under Leader.
    fn is_heir(guild_id: u32, guild: @Guild, member: @Member) -> bool {
        let top = guild.top_rank();
        *member.guild == guild_id && top < LEADER && *member.rank == top
    }

    /// A day number.
    #[inline(always)]
    fn day_of(now: u64) -> u32 {
        (now / DAY_S).try_into().unwrap()
    }
}
