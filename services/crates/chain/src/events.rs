//! The events the indexer knows (#1224), ported from `@paved/indexer` (`events.ts`): which are indexed and by which
//! contract, which are known and skipped, and which are past events kept for old blocks. The first key of an event is the
//! selector of its name (Economy's own variants are named as their structs; the ownable and upgradeable components are
//! flat, their events keep their own names). Routing is strict: a selector of no list, or an indexed event from a contract
//! that does not emit it, is a `DecodeError`, and the caller halts on it (it never guesses).
//!
//! The selectors are derived from the names at build time (`build.rs`, from `events/names.rs`). Each indexed event's
//! members are written here as the decoders read them (`Indexed::members`); `tests/events.rs` compares them with
//! `contracts/abis/*.json` and fails with the event's name when an ABI changed.

mod names;

pub use names::{IGNORED, INDEXED};

use std::fmt;

use crate::{Source, canonical};

include!(concat!(env!("OUT_DIR"), "/events.rs"));

/// An event the indexer does not accept. Every one is a halt: the indexer stops until a human rebuilds it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DecodeError {
    /// No first key, a first key that is not a felt, or the selector of no known name: a contract change the indexer was
    /// not told about. `selector` is the canonical selector, the raw text when it is not a felt, None when there is no key.
    UnknownSelector { source: Source, selector: Option<String> },
    /// An indexed event from a contract that does not emit it.
    WrongEmitter { event: Indexed, source: Source },
}

impl fmt::Display for DecodeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            DecodeError::UnknownSelector { source, selector } => write!(
                f,
                "unknown event of {}: selector {}",
                source.name(),
                selector.as_deref().unwrap_or("(none)")
            ),
            DecodeError::WrongEmitter { event, source } => {
                write!(
                    f,
                    "{} emitted by {}, which does not emit it",
                    event.name(),
                    source.name()
                )
            }
        }
    }
}

impl std::error::Error for DecodeError {}

/// The indexed events `@paved/indexer` (`events.ts`) does not read: the v2 families of #1228, which only the Rust
/// indexer keeps, as `IGNORED` there. `tests/events.rs` compares the lists with `events.ts` without them.
#[rustfmt::skip]
pub const RUST_ONLY: &[Indexed] = &[
    Indexed::Founded, Indexed::TownHallUpgraded, Indexed::LayoutSlotBought,
    Indexed::ChestGranted, Indexed::ChestDropped, Indexed::ChestOpened, Indexed::ChestClaimed, Indexed::TileBought,
    Indexed::AttackPlayed, Indexed::Scored,
];

/// The field prime, 2^251 + 17 * 2^192 + 1, as 64 hex digits.
const PRIME: &str = "0800000000000011000000000000000000000000000000000000000000000001";

/// The canonical text of a felt from its JSON-RPC form; None for anything that is not a felt (not hex, or not below the prime).
pub fn felt(value: &str) -> Option<String> {
    let text = canonical(value)?;
    let digits = &text[2..];
    (format!("{digits:0>64}").as_str() < PRIME).then_some(text)
}

/// What an event of `source` whose first key is `selector` is: `Some` of the indexed event to decode, `None` for one known
/// and skipped (ignored, or past from this source), a `DecodeError` for anything else.
pub fn route(source: Source, selector: Option<&str>) -> Result<Option<Indexed>, DecodeError> {
    let unknown = |selector: Option<String>| DecodeError::UnknownSelector { source, selector };
    let raw = selector.ok_or_else(|| unknown(None))?;
    let selector = felt(raw).ok_or_else(|| unknown(Some(raw.to_owned())))?;
    if IGNORED_SELECTORS.iter().any(|(_, known)| *known == selector) {
        return Ok(None);
    }
    let event = Indexed::ALL
        .into_iter()
        .find(|event| event.selector() == selector)
        .ok_or_else(|| unknown(Some(selector)))?;
    let emits = event.emitters().contains(&source);
    if event.past_from(source) || (!emits && event.past_elsewhere()) {
        return Ok(None);
    }
    if !emits {
        return Err(DecodeError::WrongEmitter { event, source });
    }
    Ok(Some(event))
}

impl Indexed {
    /// The contracts that emit the event. Every event that lists `Setup`, the one contract before #1182 emitted.
    pub fn emitters(self) -> &'static [Source] {
        use Indexed::*;
        use Source::*;
        match self {
            GameSpawned | GameOver => &[Challenge],
            // The wiring (#1182: Challenge's, and Account's Economy; Setup's before).
            EconomySet => &[Challenge, Account, Setup],
            CollectionSet => &[Challenge, Setup],
            // Quests and achievements (D-24) and their Cobbles and credits (cobbles-v1.md, 6.2): Missions.
            QuestDefined
            | QuestProgressed
            | QuestRetired
            | AchievementDefined
            | AchievementProgressed
            | AchievementRetired
            | QuestCobblesSet
            | AchievementCobblesSet
            | CobblesClaimed
            | CreditClaimed
            | CreditSpent => &[Missions, Setup],
            // Account's packs (cobbles-v1.md, 2) and the Cobbles a system spends (#639).
            PackSet | PackBought | CobblesSpent => &[Account, Setup],
            // Avatar's skins (cobbles-v1.md, 5).
            SkinPriced | SkinBought | SkinsActivated => &[Avatar, Setup],
            // XP (#641): on Missions under #1182, on Account since #1185.
            XpGained => &[Account, Missions, Setup],
            Sold | Purchased | Recorded | DayClosed | Settled => &[Economy],
            Transfer => &[Collection],
            // The PvP attacks (#643), and their moves (#1228, part 4).
            AttackOpened | AttackFinished | AttackSkipped | AttackPlayed => &[Arena],
            // The Vault's claims (D-31) and the players' names (PLAYER-RENAME).
            Claimed | Collected => &[Vault],
            Renamed => &[Avatar],
            // The estate (#1228): Account's Hall component, then its chests and its shop.
            Founded | TownHallUpgraded | LayoutSlotBought => &[Account],
            ChestGranted | ChestDropped | ChestOpened | ChestClaimed | TileBought => &[Account],
            // The guilds (#1230).
            GuildCreated | GuildSettingsChanged | GuildDisbanded | MemberJoined | MemberLeft | MemberKicked
            | RankChanged | LeaderChanged | RotationClaimed | RotationCancelled => &[Guild],
            // The Joust (#1229, part 3), in Guild.
            JoustRegistered | JoustPaired | JoustEntered | JoustRecorded | JoustSettled | JoustClaimed => &[Guild],
            // The Expedition (#1229, part 4), in Voyage.
            BagDrawn | ExpeditionDrawn | ExpeditionPlayed | ExpeditionClaimed => &[Voyage],
            // The Masterpiece (#1229, part 5) and the Colossus (part 6), each its own class.
            DayBagDrawn | MasterpieceOpened | MasterpiecePlayed | MasterpieceClaimed => &[Masterpiece],
            ColossusOpened | BoardRaised | TilePlaced | TierReached | ColossusCompleted | ColossusClaimed => {
                &[Colossus]
            }
            // The crowns a guild's requirements read (#1230).
            CrownsSettled | CrownsSet | CrownsHeld | CrownsReleased | OpponentDrawn | SeasonClosed | SeasonClockSet => {
                &[Matchmaker]
            }
            // The village (#1228, part 3): Village's layouts.
            LayoutSaved | LayoutActivated => &[Village],
            // The accounts' key history (#1230, part 3).
            OwnerAdded | OwnerRemoved => &[Accounts],
            // Trial's seeded games and prize claims (#1229, part 1a), the Puzzle's results (part 1b).
            TrialStarted | TrialOver | PuzzleRecorded | PuzzlePrizeClaimed => &[Trial],
            // A player's records (#1228, part 5b): the structures their Challenge games close.
            Scored => &[Challenge],
            // The weekly Tournament (#1229, part 2).
            TournamentRegistered | TournamentDrawn | TournamentEntered | TournamentRecorded | TournamentClaimed => {
                &[Tournament]
            }
        }
    }

    /// An event `source` emitted in the past and no longer does, skipped: Arena's game events are an attack's replay (#643),
    /// Challenge's quests and achievements are from before D-24 (P-51 ruling 5).
    pub fn past_from(self, source: Source) -> bool {
        use Indexed::*;
        match source {
            Source::Arena => matches!(self, GameSpawned | GameOver | Scored),
            Source::Challenge => matches!(
                self,
                QuestDefined
                    | QuestProgressed
                    | QuestRetired
                    | AchievementDefined
                    | AchievementProgressed
                    | AchievementRetired
            ),
            _ => false,
        }
    }

    /// An event whose name a past event of another contract had, skipped from any source that does not emit it: `Claimed`,
    /// Challenge's prize claim before D-20, the Vault's since D-31.
    pub fn past_elsewhere(self) -> bool {
        self == Indexed::Claimed
    }

    /// The members as the decoders read them, in the declared order: `k` a key, `d` data, then the name and the type (its
    /// last path segment; `STRUCTS` gives the members of a struct type).
    pub fn members(self) -> &'static str {
        use Indexed::*;
        match self {
            GameSpawned => {
                "k game_id u32, k player_id felt252, d mode u8, d day_id u64, d start_time u64, d price felt252"
            }
            GameOver => {
                "k game_id u32, k player_id felt252, k day_id u64, d mode u8, d score u32, d start_time u64, d end_time u64"
            }
            EconomySet => "d economy ContractAddress",
            CollectionSet => "d collection ContractAddress",
            QuestDefined => "k quest_id u32, d schedule QuestSchedule, d tasks Span<QuestTask>, d conditions Span<u32>",
            QuestProgressed | AchievementProgressed => "k player_id felt252, k task_id u32, d count u32",
            QuestRetired => "k quest_id u32",
            AchievementDefined => {
                "k achievement_id u32, d window AchievementWindow, d tasks Span<AchievementTask>, d points u16"
            }
            AchievementRetired => "k achievement_id u32",
            QuestCobblesSet => "k quest_id u32, d cobbles u8, d kind u8",
            AchievementCobblesSet => "k achievement_id u32, d cobbles u8",
            CobblesClaimed => "k player_id felt252, d kind u8, d id u32, d period u64, d cobbles u8, d balance u64",
            CreditClaimed => "k player_id felt252, d kind u8, d period u64, d credits u16",
            CreditSpent => "k player_id felt252, d game_id u32, d credits u16",
            PackSet => "k pack_id u8, d cobbles u32, d price u128, d active bool",
            PackBought => {
                "k player_id felt252, d pack_id u8, d cobbles u32, d price u128, d referrer ContractAddress, d balance u64"
            }
            SkinPriced => "k theme u8, k plan u8, d cobbles u8",
            SkinBought => "k player_id felt252, d theme u8, d plan u8, d cobbles u8, d balance u64",
            SkinsActivated => "k player_id felt252, d active felt252",
            CobblesSpent => {
                "k player_id felt252, d spender ContractAddress, d reason felt252, d cobbles u32, d balance u64"
            }
            XpGained => "k player_id felt252, d source u8, d xp u32, d total u32, d level u16",
            Sold => concat!(
                "k player_id felt252, d price u256, d referrer ContractAddress, d referral u256, d burned_quote u256, ",
                "d burned u256, d margin u256, d supply u256, d vault_paved u256"
            ),
            Purchased => concat!(
                "k game_id u32, k player_id felt252, d day u64, d stake u8, d price u256, d referrer ContractAddress, ",
                "d referral u256, d burned_quote u256, d burned u256, d margin u256, d supply u256, d factor u32, ",
                "d reference u128, d vault_paved u256"
            ),
            Recorded => "k game_id u32, d score u32, d expired bool",
            DayClosed => "k day u64, d mean u64, d weight u32, d prior u64, d ema_after u64",
            Settled => "k game_id u32, k player_id felt252, d day u64, d score u32, d threshold u64, d reward u128",
            Transfer => "k from ContractAddress, k to ContractAddress, k token_id u256",
            AttackOpened => {
                "k attacker ContractAddress, k defender ContractAddress, d id u32, d npc bool, d offer u8, d target u32, d tiles u8"
            }
            AttackFinished => concat!(
                "k attacker ContractAddress, k defender ContractAddress, d id u32, d game_id u32, d score u32, ",
                "d stars u8, d surrendered bool, d gained u32, d lost u32"
            ),
            AttackSkipped => "k attacker ContractAddress, k defender ContractAddress, d id u32",
            AttackPlayed => concat!(
                "k attacker ContractAddress, d id u32, d index u8, d plan u8, d discard bool, d orientation u8, d x u32, ",
                "d y u32, d score u32"
            ),
            Claimed => "k account ContractAddress, d amount u256",
            Collected => "k holder ContractAddress, d recipient ContractAddress, d amount u256",
            Renamed => "k player_id felt252, d name ByteArray, d cobbles u16, d count u32",
            Founded => "k player_id felt252, d starter u8",
            TownHallUpgraded => "k player_id felt252, d level u8, d slots u8",
            LayoutSlotBought => "k player_id felt252, d slot u8",
            ChestGranted => "k player_id felt252, d rank u8, d league u8, d origin u8, d index u8",
            ChestDropped => "k player_id felt252, d rank u8, d origin u8, d reason u8",
            ChestOpened => "k player_id felt252, d rank u8, d origin u8, d plans u32, d cobbles u8",
            ChestClaimed => "k player_id felt252, d plan u8, d copies u16",
            GuildCreated => concat!(
                "k guild_id u32, d leader ContractAddress, d name felt252, d emblem u32, d join_type u8, ",
                "d min_level u16, d min_crowns u32"
            ),
            GuildSettingsChanged => "k guild_id u32, d emblem u32, d join_type u8, d min_level u16, d min_crowns u32",
            GuildDisbanded | RotationCancelled => "k guild_id u32",
            MemberJoined => "k guild_id u32, d player ContractAddress, d via u8, d by ContractAddress",
            MemberLeft => "k guild_id u32, d player ContractAddress",
            MemberKicked => "k guild_id u32, d player ContractAddress, d by ContractAddress",
            RankChanged => "k guild_id u32, d player ContractAddress, d rank u8, d by ContractAddress",
            LeaderChanged => "k guild_id u32, d from ContractAddress, d to ContractAddress, d cause u8",
            RotationClaimed => "k guild_id u32, d heir ContractAddress, d by ContractAddress",
            CrownsSettled => concat!(
                "k attacker ContractAddress, k defender ContractAddress, d stars u8, d offer u8, d cost u8, ",
                "d gained u32, d lost u32, d attacker_crowns u32, d defender_crowns u32"
            ),
            CrownsSet => "k village ContractAddress, d crowns u32",
            CrownsHeld => "k village ContractAddress, d held u32, d crowns u32",
            CrownsReleased => "k village ContractAddress, d released u32, d crowns u32",
            OpponentDrawn => {
                "k attacker ContractAddress, d opponent ContractAddress, d offer u8, d cost u8, d draw_index u32, d paid bool"
            }
            SeasonClosed => concat!(
                "k village ContractAddress, d season u32, d league u8, d attacks u16, d reward u8, d crowns u32, ",
                "d reset u32"
            ),
            SeasonClockSet => "d start u64",
            TileBought => "k player_id felt252, d day u32, d slot u8, d plan u8, d price u32",
            LayoutSaved => {
                "k player_id felt252, d slot u8, d tiles u8, d slots u8, d score u32, d active bool, d packed Span<felt252>"
            }
            LayoutActivated => "k player_id felt252, d slot u8",
            OwnerAdded => "k new_owner_guid felt252",
            OwnerRemoved => "k removed_owner_guid felt252",
            TrialStarted => "k game_id u32, k player ContractAddress, d context u64, d deck_seed felt252",
            TrialOver => "k game_id u32, k player ContractAddress, d context u64, d score u32, d recorded bool",
            PuzzleRecorded => concat!(
                "k day u32, k player ContractAddress, d game_id u32, d score u32, d time u64, d order u64, d best bool, ",
                "d leader bool"
            ),
            PuzzlePrizeClaimed => "k player ContractAddress, d day u32, d cobbles u32",
            Scored => "k game_id u32, d player_id felt252, d category u8, d size u32, d points u32",
            TournamentRegistered => "k week u32, k player ContractAddress, d group u8, d index u32",
            TournamentDrawn => "k week u32, d word felt252",
            TournamentEntered => {
                "k week u32, k player ContractAddress, d round u8, d game_id u32, d into u8, d bracket u32, d seat u8"
            }
            TournamentRecorded => {
                "k week u32, k player ContractAddress, d round u8, d game_id u32, d score u32, d time u64"
            }
            TournamentClaimed => "k week u32, k player ContractAddress, d reached u8, d champion bool, d cobbles u32",
            JoustRegistered => "k week u32, k guild_id u32, d by ContractAddress, d rating i32, d band u8, d index u32",
            JoustPaired => "k week u32, d word felt252",
            JoustEntered => "k week u32, k player ContractAddress, d guild_id u32, d game_id u32, d game u8",
            JoustRecorded => concat!(
                "k week u32, k player ContractAddress, d guild_id u32, d game_id u32, d score u32, d best u32, ",
                "d total u64"
            ),
            JoustSettled => concat!(
                "k week u32, k guild_id u32, d opponent u32, d total u64, d outcome u8, d before i32, ",
                "d after i32"
            ),
            JoustClaimed => "k week u32, k player ContractAddress, d guild_id u32, d cobbles u32",
            BagDrawn => "k kind u8, k period u32, d bag felt252",
            ExpeditionDrawn => {
                "k player_id felt252, k period u32, d game_id u32, d day u8, d hand u64, d drawn u8, d lost u8"
            }
            ExpeditionPlayed => concat!(
                "k player_id felt252, k period u32, d card u8, d plan u8, d orientation u8, d x u32, d y u32, ",
                "d total u32, d done u8"
            ),
            ExpeditionClaimed => "k player_id felt252, k period u32, d tier u8, d cobbles u32",
            DayBagDrawn => "k kind u8, k period u32, k day u8, d bag felt252",
            MasterpieceOpened => "k player_id felt252, k period u32, d game_id u32, d day u8, d hand u8",
            MasterpiecePlayed => concat!(
                "k player_id felt252, k period u32, d plan u8, d orientation u8, d x u32, d y u32, d points u32, ",
                "d size u16, d score u32, d bucket u8, d hand u8"
            ),
            MasterpieceClaimed => {
                "k player_id felt252, k period u32, d place u32, d counted u32, d tier u8, d cobbles u32"
            }
            ColossusOpened => "k period u32, d rings u8, d seed felt252",
            BoardRaised => "k period u32, d board u32, d stones u32",
            TilePlaced => concat!(
                "k player_id felt252, k period u32, d board u32, d card u8, d plan u8, d orientation u8, d x u32, ",
                "d y u32, d stones u32, d sealed Span<u32>, d gauge u32"
            ),
            TierReached => "k period u32, d tier u8, d at u64",
            ColossusCompleted => "k period u32, d capstone felt252",
            ColossusClaimed => "k player_id felt252, k period u32, d tiers u8, d place u8, d cobbles u32",
        }
    }
}

/// The struct types of the indexed events' members, as the decoders read them: the name and the members, each a name and
/// a type. A `Span<T>` is a length, then that many `T`.
pub const STRUCTS: &[(&str, &str)] = &[
    ("QuestSchedule", "start u64, end u64, duration u32, interval u32"),
    ("QuestTask", "task_id u32, total u32"),
    ("AchievementWindow", "start u64, end u64"),
    ("AchievementTask", "task_id u32, total u32"),
    ("u256", "low u128, high u128"),
];
