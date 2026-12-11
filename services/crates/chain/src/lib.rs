//! The chain's reader (docs/architecture/services.md, section 2; #1223), ported from `@paved/indexer` (`chain.ts`, `throttle.ts`, `deployment.ts`):
//! the four JSON-RPC 0.10 read calls, the throttle every call goes through, and the deployment file. The indexer holds
//! no key and sends nothing: this crate knows only read methods. Nothing a node or a transport says is logged as it is,
//! and the node's URL never is (`rpc::redact`).
//!
//! The events' catalogue and routing are `events` (#1224); storing them and following the chain is #1225.

pub mod deployment;
pub mod events;
pub mod reader;
pub mod rpc;
pub mod throttle;

#[cfg(feature = "fake-node")]
pub mod fake;

use std::fmt;

/// An error of a read. A transport or node error names the method and a code, never the provider's text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Error {
    /// A JSON-RPC error answer. `page_size_too_big`: the node refused a `getEvents` page as too big, by its code (31) or
    /// by its text (read for that and dropped).
    Rpc {
        method: &'static str,
        code: i64,
        page_size_too_big: bool,
    },
    /// HTTP 429, or JSON-RPC -32011 whatever the status; `retry_after` is the answer's Retry-After, when it gave one.
    RateLimited {
        method: &'static str,
        cause: &'static str,
        retry_after: Option<std::time::Duration>,
    },
    /// No answer: the connection, the timeout, or the body cut short. `kind` is a fixed word, never the transport's text.
    Transport { method: &'static str, kind: &'static str },
    /// An HTTP status other than 2xx with no JSON-RPC error in the body.
    Http { method: &'static str, status: u16 },
    /// A body that is not JSON-RPC.
    NotJson { method: &'static str },
    /// An answer the reader does not accept (another height, no commitments, an event not asked): the step is retried.
    BadAnswer(String),
    /// The node is another chain than the deployment file's: nothing is read from it.
    WrongChain { found: String, expected: String },
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Rpc { method, code, .. } => write!(f, "{method}: JSON-RPC error {code}"),
            Error::RateLimited { method, cause, .. } => write!(f, "{method}: rate limited ({cause})"),
            Error::Transport { method, kind } => write!(f, "{method}: transport error {kind}"),
            Error::Http { method, status } => write!(f, "{method}: HTTP {status}"),
            Error::NotJson { method } => write!(f, "{method}: an answer that is not JSON"),
            Error::BadAnswer(text) => f.write_str(text),
            Error::WrongChain { found, expected } => {
                write!(f, "the node's chain id {found} is not the deployment file's {expected}")
            }
        }
    }
}

impl std::error::Error for Error {}

/// The canonical text of a felt: lowercase 0x hex, no leading zeros; None for anything but 0x and 1 to 64 hex digits.
pub fn canonical(value: &str) -> Option<String> {
    let digits = value.strip_prefix("0x").or_else(|| value.strip_prefix("0X"))?;
    if digits.is_empty() || digits.len() > 64 || !digits.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let trimmed = digits.trim_start_matches('0');
    Some(format!(
        "0x{}",
        if trimmed.is_empty() {
            "0".into()
        } else {
            trimmed.to_ascii_lowercase()
        }
    ))
}

/// An event's selector, `starknet_keccak(name)`: the Keccak-256 of the name, its 250 low bits, canonical.
pub fn selector(name: &str) -> String {
    use sha3::Digest;
    let mut digest: [u8; 32] = sha3::Keccak256::digest(name.as_bytes()).into();
    digest[0] &= 0x03;
    let hex: String = digest.iter().map(|byte| format!("{byte:02x}")).collect();
    canonical(&format!("0x{hex}")).unwrap_or_default()
}

/// The contracts the indexer reads, in the order their events are fetched. `Setup` is never named by a deployment: it is
/// `Account` and `Missions` when a file from before #1182 names the one Setup as both.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Source {
    Challenge,
    Account,
    Missions,
    Setup,
    Economy,
    Collection,
    Arena,
    Vault,
    Avatar,
    /// The guilds (#1195), read by this indexer only (`rust_only`).
    Guild,
    /// The crowns a guild's requirements read (#1230), by this indexer only (`rust_only`).
    Matchmaker,
    /// The village's layouts (#1189), read by this indexer only (`rust_only`).
    Village,
    /// The seeded games (#1193), read by this indexer only (`rust_only`).
    Trial,
    /// The weekly Tournament (#1194), read by this indexer only (`rust_only`).
    Tournament,
    /// The week-long boards (#1197): the Expedition and its bags, read by this indexer only (`rust_only`).
    Voyage,
    /// The weekly Masterpiece (#1198): its days' cards and its boards, read by this indexer only (`rust_only`).
    Masterpiece,
    /// The weekly Colossus (#1199): its sites, their boards and tiles, read by this indexer only (`rust_only`).
    Colossus,
    /// Every account's key changes (#1230, part 3), read with no address (the accounts are not known in advance) when the
    /// deployment file asks for the key history; by this indexer only (`rust_only`).
    Accounts,
}

impl Source {
    pub const ALL: [Source; 18] = [
        Source::Challenge,
        Source::Account,
        Source::Missions,
        Source::Setup,
        Source::Economy,
        Source::Collection,
        Source::Arena,
        Source::Vault,
        Source::Avatar,
        Source::Guild,
        Source::Matchmaker,
        Source::Village,
        Source::Trial,
        Source::Tournament,
        Source::Voyage,
        Source::Masterpiece,
        Source::Colossus,
        Source::Accounts,
    ];

    pub fn name(self) -> &'static str {
        match self {
            Source::Challenge => "challenge",
            Source::Account => "account",
            Source::Missions => "missions",
            Source::Setup => "setup",
            Source::Economy => "economy",
            Source::Collection => "collection",
            Source::Arena => "arena",
            Source::Vault => "vault",
            Source::Avatar => "avatar",
            Source::Guild => "guild",
            Source::Matchmaker => "matchmaker",
            Source::Village => "village",
            Source::Trial => "trial",
            Source::Tournament => "tournament",
            Source::Voyage => "voyage",
            Source::Masterpiece => "masterpiece",
            Source::Colossus => "colossus",
            Source::Accounts => "accounts",
        }
    }

    /// The events fetched of a source by `getEvents`'s `keys` filter (the alternatives of the selector); None for a source
    /// whose every event is read. The Vault (D-31) emits many events no table reads, and its `Transfer` shares a name with
    /// Collection's mint: only its claims are fetched. Avatar: the names and the skins only (#1182).
    pub fn filtered(self) -> Option<&'static [&'static str]> {
        match self {
            Source::Vault => Some(&["Claimed", "Collected"]),
            Source::Avatar => Some(&["Renamed", "SkinPriced", "SkinBought", "SkinsActivated"]),
            // The guilds' membership and log, and the Joust's weeks (#1229, part 3); not the nonces of their signed messages
            // (the social service's), nor the Joust's `Trial`, calendar or VRF settings.
            Source::Guild => Some(&[
                "GuildCreated",
                "GuildSettingsChanged",
                "GuildDisbanded",
                "MemberJoined",
                "MemberLeft",
                "MemberKicked",
                "RankChanged",
                "LeaderChanged",
                "RotationClaimed",
                "RotationCancelled",
                "JoustRegistered",
                "JoustPaired",
                "JoustEntered",
                "JoustRecorded",
                "JoustSettled",
                "JoustClaimed",
            ]),
            // The villages' crowns, the calls that roll them into a season (a draw, a season's close) and the seasons'
            // clock: not the shields, the leagues reached or the wiring.
            Source::Matchmaker => Some(&[
                "CrownsSettled",
                "CrownsSet",
                "CrownsHeld",
                "CrownsReleased",
                "OpponentDrawn",
                "SeasonClosed",
                "SeasonClockSet",
            ]),
            // The layouts, not the games its engine lays them in (`Built`, `GameOver`: no game of a player's).
            Source::Village => Some(&["LayoutSaved", "LayoutActivated"]),
            // The seeded games' starts and ends, the Puzzle's results, the prizes claimed; not their engine's game events.
            Source::Trial => Some(&["TrialStarted", "TrialOver", "PuzzleRecorded", "PuzzlePrizeClaimed"]),
            // The week's registrations, draw, games and claims, not its calendar's or its owner's settings.
            Source::Tournament => Some(&[
                "TournamentRegistered",
                "TournamentDrawn",
                "TournamentEntered",
                "TournamentRecorded",
                "TournamentClaimed",
            ]),
            // The Expedition's bags, draws, moves and claims (#1229, part 4): not its calendar's, VRF's or engine's events,
            // nor the Masterpiece's day bags (another class).
            Source::Voyage => Some(&["BagDrawn", "ExpeditionDrawn", "ExpeditionPlayed", "ExpeditionClaimed"]),
            // The Masterpiece's days' cards, opens, moves and claims (#1229, part 5): not its calendar's, VRF's or engine's
            // events, nor the week bags of its Ration component (`BagDrawn`, never emitted by this class).
            Source::Masterpiece => Some(&[
                "DayBagDrawn",
                "MasterpieceOpened",
                "MasterpiecePlayed",
                "MasterpieceClaimed",
            ]),
            // The Colossus's sites, boards, tiles, tiers, completions and claims (#1229, part 6): not its calendar's or VRF's.
            Source::Colossus => Some(&[
                "ColossusOpened",
                "BoardRaised",
                "TilePlaced",
                "TierReached",
                "ColossusCompleted",
                "ColossusClaimed",
            ]),
            // OpenZeppelin's account component: a key added (at its initialisation and each `set_public_key`), removed.
            Source::Accounts => Some(&["OwnerAdded", "OwnerRemoved"]),
            _ => None,
        }
    }

    /// A source `@paved/indexer` (TypeScript) does not read: its events are this indexer's only.
    pub fn rust_only(self) -> bool {
        matches!(
            self,
            Source::Guild
                | Source::Matchmaker
                | Source::Village
                | Source::Trial
                | Source::Tournament
                | Source::Voyage
                | Source::Masterpiece
                | Source::Colossus
                | Source::Accounts
        )
    }
}
