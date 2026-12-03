//! Level component (#1181, A3; v2 #1185): a player's XP and level (#641,
//! `docs/architecture/xp-level.md`), in `Account`. The XP sits in the purse's slot with the
//! cobbles (`Ledger` port, local): a grant reads and writes that one slot, and a purchase that
//! asks a level reads it with the balance. The level is computed from the XP
//! (`paved::level::curve`), never stored; the XP stops at `XP_CAP`, the level at `LEVEL_CAP`.
//! A game over grants here (`grant`, the remote side of the `Spoils` port).
//!
//! No storage. Its event, `XpGained`, is flat in its host's event enum.

#[starknet::component]
pub mod LevelComponent {
    use paved::level::curve::{LEVEL_CAP, MAX_GRANT_XP, XP_ATTACK, XP_STORY, level_floor, level_of};
    use paved::missions::tutorial::account_facts;
    use paved::ports::access::AccessPort;
    use paved::ports::facts::pack_credit;
    use paved::ports::ledger::LedgerPort;
    use paved::ports::spoils::Spoils;
    use paved::purse::errors;
    use paved::purse::packing::PurseTrait;
    use paved::systems::account::PlayerLevel;
    use starknet::get_caller_address;

    #[storage]
    pub struct Storage {}

    #[event]
    #[derive(Drop, starknet::Event)]
    pub enum Event {
        XpGained: XpGained,
    }

    /// XP credited to a player (#641, #1185): `source` 2 Story stars (one event per run), 3 a PvP
    /// attack (1 and 4, the Challenge and a defence, were v1's); `xp` the XP kept (a grant over
    /// `XP_CAP` is cut, 0 at the cap), `total` and `level` the player's after it.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct XpGained {
        #[key]
        pub player_id: felt252,
        pub source: u8,
        pub xp: u32,
        pub total: u32,
        pub level: u16,
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Access: AccessPort<TContractState>,
        impl Ledger: LedgerPort<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// Grants `player_id` the spoils of one game over (`paved::ports::spoils`, #1185): an
        /// allowlisted reporter only, from a source that gives XP, at most `MAX_GRANT_XP`. The XP
        /// (stopped at `XP_CAP`) and the cobbles are added in one read and one write of the
        /// purse's slot; `XpGained` says what XP was kept. The chest is `ChestComponent`'s
        /// (#1187), granted by the host after this. A grant of nothing writes nothing. Returns the
        /// cobbles after it.
        #[inline(always)]
        fn grant(
            ref self: ComponentState<TContractState>, player_id: felt252, spoils: Spoils,
        ) -> u64 {
            // [Check] Caller is a reporter, a source, an amount
            let mut contract = self.get_contract_mut();
            Access::assert_reporter(@contract, get_caller_address());
            assert(
                spoils.source == XP_ATTACK || spoils.source == XP_STORY, errors::INVALID_XP_SOURCE,
            );
            assert(spoils.xp <= MAX_GRANT_XP, errors::INVALID_XP);
            // [Effect] The XP and the cobbles, in one write of the slot
            let mut purse = Ledger::account(@contract, player_id);
            let kept = purse.add_xp(spoils.xp);
            purse.cobbles += spoils.cobbles.into();
            if kept != 0 || spoils.cobbles != 0 {
                Ledger::set_account(ref contract, player_id, purse);
            }
            if spoils.xp != 0 {
                self
                    .emit(
                        XpGained {
                            player_id,
                            source: spoils.source,
                            xp: kept,
                            total: purse.xp,
                            level: level_of(purse.xp),
                        },
                    );
            }
            purse.cobbles
        }

        /// The XP and level of a player; level 1 at 0 XP; `next` is `floor` at `LEVEL_CAP`.
        #[inline(always)]
        fn player_level(self: @ComponentState<TContractState>, player_id: felt252) -> PlayerLevel {
            let xp = Ledger::account(self.get_contract(), player_id).xp;
            let level = level_of(xp);
            let floor: u32 = level_floor(level).try_into().unwrap();
            let next = if level >= LEVEL_CAP {
                floor
            } else {
                level_floor(level + 1).try_into().unwrap()
            };
            PlayerLevel { xp, level, floor, next }
        }

        /// The tutorial's facts of `player_id` this contract holds (#1191, `IFacts`): a chest
        /// opened (`opened`, the host's `ChestComponent`), a tile bought, the level.
        #[inline(always)]
        fn facts(self: @ComponentState<TContractState>, player_id: felt252, opened: u32) -> u32 {
            let purse = Ledger::account(self.get_contract(), player_id);
            account_facts(opened, purse.shop, purse.xp)
        }

        /// Credits `player_id` `cobbles` and returns the balance after it with the facts
        /// (`IFactsCredit::credit_facts`, #1191): an allowlisted reporter only, one read and one
        /// write of the purse's slot, as `IPurse::credit`.
        fn credit_facts(
            ref self: ComponentState<TContractState>, player_id: felt252, cobbles: u32, opened: u32,
        ) -> felt252 {
            // [Check] Caller is a reporter (`Missions`)
            let mut contract = self.get_contract_mut();
            Access::assert_reporter(@contract, get_caller_address());
            // [Effect] The cobbles
            let mut purse = Ledger::account(@contract, player_id);
            purse.cobbles += cobbles.into();
            Ledger::set_account(ref contract, player_id, purse);
            pack_credit(purse.cobbles, account_facts(opened, purse.shop, purse.xp))
        }
    }
}
