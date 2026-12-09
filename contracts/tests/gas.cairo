//! Gas baseline of one `Challenge.build` call on five scenarios (phase P0), and of the spawns and
//! the Vault's calls since.
//!
//! Each test plays a deterministic sequence of moves and isolates the L2 (Sierra) gas of the LAST
//! `build` call only: the gas available to the test is read right before and right after that
//! call, so the setup, the spawn and the preparatory moves are excluded. Every scenario asserts a
//! ceiling set 5 % above the figure measured on the pinned toolchain, so a regression fails CI.
//!
//! The tile held by the builder is overwritten with the plan we want (same technique as the e2e
//! tests), so the sequences do not depend on the random draw. Plans are kept within the
//! composition of the deck: no plan is used more often than the Base deck contains it.
//!
//! Plans are written `Center, NW, N, NE, E, SE, S, SW, W` (see `types/plan.cairo`). Used below:
//! - `RFFFRFFFR`: a straight W-E road.
//! - `FFCFFFCFF`: two separate city caps, on the N and S edges.
//! - `CFFFCFFFC`: a city corridor, W-E when facing North, N-S when facing East.
//! - `FFFFCCCFF`: a city corner, E+S when facing North, S+W East, W+N South, N+E West.
//! - `CCCCCFFFC`: a city T-junction, N+E+W when facing North, S+E+W when facing South.
//! - `FFFFFFCFF`: a city cap on the S edge, facing North; W edge facing East, N edge facing South.
//! - `RFRFFFFFR`: a road curve N+W facing North, E+N East, S+E South, W+S West; one forest in the
//!   corner between the roads and one around the outside.
//! - `RFFFRFFFR`: a straight road, W-E facing North, N-S facing East, forests on both sides.
//! - `WFFFFFFFF`: a wonder (its centre) in a ring of forest on every edge.
//! The starter tile (`RFFFRFCFR`, facing South) is a city cap on its N edge with a W-E road.

use core::hash::HashStateTrait;
use core::num::traits::Zero;
use core::poseidon::PoseidonTrait;
use core::testing::get_available_gas;
use openzeppelin_interfaces::erc20::{IERC20Dispatcher, IERC20DispatcherTrait};
use openzeppelin_interfaces::erc4626::{ERC4626ABIDispatcher, ERC4626ABIDispatcherTrait};
use openzeppelin_interfaces::votes::{IVotesDispatcher, IVotesDispatcherTrait};
use paved::attack::packing::pack as pack_attack;
use paved::avatar::look::look_of;
use paved::chests::packing::{Chests, ChestsPacking};
use paved::components::bucketable::{IBucketableDispatcher, IBucketableDispatcherTrait};
use paved::components::guild::IGuildDispatcherTrait;
use paved::components::joust::IJoustDispatcherTrait;
use paved::components::leagueable::{
    ILeagueableDispatcher, ILeagueableDispatcherTrait, LeagueRecord, LeagueRecordPacking,
};
use paved::components::ownable::{IOwnableDispatcher, IOwnableDispatcherTrait};
use paved::components::schedulable::{
    ISchedulableAdminDispatcher, ISchedulableAdminDispatcherTrait, ISchedulableDispatcher,
    ISchedulableDispatcherTrait,
};
use paved::components::seasonable::{ISeasonableDispatcher, ISeasonableDispatcherTrait};
use paved::constants::{self, CENTER};
use paved::engine::{
    Board, BoardTile, IEngineHostDispatcher, IEngineHostDispatcherTrait, MoveRandom, ReplayMove,
};
use paved::estate::inventory::{add as stock_add, copies as stock_copies, locate as stock_locate};
use paved::estate::rules::hall_byte;
use paved::mocks::drawer::{IDrawHarnessDispatcher, IDrawHarnessDispatcherTrait};
use paved::mocks::engine_host::{IEngineHostMockDispatcher, IEngineHostMockDispatcherTrait};
use paved::mocks::facts::{IFactsMockDispatcher, IFactsMockDispatcherTrait};
use paved::mocks::schedule_host::{IScheduleProbeDispatcher, IScheduleProbeDispatcherTrait};
use paved::mocks::standing::IStandingMockDispatcherTrait;
use paved::models::game::{GameImpl, GameTrait};
use paved::ports::estate::{IEstateDispatcher, IEstateDispatcherTrait};
use paved::ports::facts::{IFactsDispatcher, IFactsDispatcherTrait};
use paved::ports::herald::{
    IHeraldDispatcher, IHeraldDispatcherTrait, MODE_CHALLENGE, Outcome, OutcomeTrait,
};
use paved::ports::organiser::IOrganiserDispatcherTrait;
use paved::ports::purse::{IPurseDispatcher, IPurseDispatcherTrait};
use paved::ports::spoils::{ISpoilsDispatcher, ISpoilsDispatcherTrait, Spoils, SpoilsTrait};
use paved::schedule::clock::{
    KIND_EXPEDITION, Schedule, default_of, starts_at as schedule_starts_at,
};
use paved::seed::SeedSource;
use paved::shop::rules::{DAY as SHOP_DAY, offer_at, offers, price as shop_price};
use paved::systems::account::{
    IAccountChestsDispatcher, IAccountChestsDispatcherTrait, IAccountDispatcher,
    IAccountDispatcherTrait, IAccountEstateDispatcher, IAccountEstateDispatcherTrait,
    IAccountLevelDispatcher, IAccountLevelDispatcherTrait, IAccountPacksDispatcher,
    IAccountPacksDispatcherTrait, IAccountShopDispatcher, IAccountShopDispatcherTrait, Purse,
    PursePacking, XP_ATTACK,
};
use paved::systems::arena::{IArenaDispatcher, IArenaDispatcherTrait};
use paved::systems::avatar::{
    IAvatarDispatcher, IAvatarDispatcherTrait, IAvatarNameDispatcher, IAvatarNameDispatcherTrait,
    IAvatarSkinsDispatcher, IAvatarSkinsDispatcherTrait,
};
use paved::systems::challenge::Challenge::InternalTrait;
use paved::systems::challenge::{
    Challenge, IChallengeDispatcherTrait as ChallengeDispatcherTrait, IChallengeDrawDispatcher,
    IChallengeDrawDispatcherTrait,
};
use paved::systems::economy::IEconomyDispatcherTrait;
use paved::systems::matchmaker::{
    IMatchmakerAdminDispatcher, IMatchmakerAdminDispatcherTrait, IMatchmakerDispatcher,
    IMatchmakerDispatcherTrait,
};
use paved::systems::missions::{
    CLAIM_SEASON, DAILY, DAY, IMissionsCobblesDispatcher, IMissionsCobblesDispatcherTrait,
    IMissionsDispatcher, IMissionsDispatcherTrait, IMissionsLeagueDispatcher,
    IMissionsLeagueDispatcherTrait, IMissionsMilestonesDispatcher,
    IMissionsMilestonesDispatcherTrait, WEEKLY,
};
use paved::systems::story::{
    IStoryAccountDispatcher, IStoryAccountDispatcherTrait, IStoryDispatcher, IStoryDispatcherTrait,
    StoryMove, StoryTile,
};
use paved::systems::tournament::{ITournamentDispatcherTrait, ITournamentWiringDispatcherTrait};
use paved::systems::trial::{
    IPuzzleDispatcherTrait, ITrialDispatcherTrait, ITrialWiringDispatcherTrait,
};
use paved::systems::vault::{IVaultDispatcher, IVaultDispatcherTrait};
use paved::systems::village::{
    IVillageAdminDispatcher, IVillageAdminDispatcherTrait, IVillageDispatcher,
    IVillageDispatcherTrait,
};
use paved::types::mode::Mode;
use paved::types::orientation::Orientation;
use paved::types::plan::Plan;
use paved::village::packing::{LayoutTile, encode as encode_layout};
use quiver_achievement::types::task::AchievementTask;
use quiver_achievement::types::window::AchievementWindow;
use quiver_quest::types::schedule::QuestSchedule;
use quiver_quest::types::task::QuestTask;
use snforge_std::fs::{FileParser, FileTrait};
use snforge_std::{
    CheatSpan, ContractClassTrait, DeclareResultTrait, cheat_caller_address, declare,
    interact_with_state, map_entry_address, mock_call, start_cheat_block_timestamp_global,
    start_cheat_caller_address, start_cheat_transaction_hash_global, stop_cheat_caller_address,
    store as store_felts, test_address,
};
use starknet::ContractAddress;
use crate::setup::setup;
use crate::setup::setup::{
    ANYONE, IChallengeDispatcherTrait, OWNER, PAVED, PLAYER, Systems, TestStore, TestStoreTrait,
    next_tx,
};

// Ceilings: measured figure + 5 %, rounded up (see docs/measures/baseline.md).
// CHALLENGE-VRF (#645): every move that leaves a tile to queue draws it from the VRF (about 1.0M on
// the devnet mock, z24 against a0), and every spawn draws once; a0 to f, l, m, n, s and z5 are
// reset to measured + 5 % (l and s: a move that ends the game reads it once more), as
// `docs/measures/baseline.md`, "After CHALLENGE-VRF", says.
// #1211 (A7, Challenge on `Engine`): a move reads the game once, the engine drawing after it:
// a0, a, c, d, e, f and z25 lowered by 60,783, l and z24 by 60,863 and s by 83,583, the measured
// decrease (test profile). The closings (g, i, k, x, y, z6) rise by the call, +160,590, and the
// spawns (m, n, z5) by +198,700 (z5 +198,900): each still under its ceiling, none moved.
pub const CEILING_OPEN: u128 = 6031976;
pub const CEILING_SIMPLE: u128 = 6530912;
// G5 cut the draw that follows each build (a table of bits, popcount by one product) and reset
// a0 to e, m and n to measured + 5 % (`docs/measures/baseline.md`, "After G5"). c and e had been
// raised by G1 (the draw read another deck on the same seed). f's measured + 5 % (19,032,185)
// would be above its ceiling, which is kept.
// G7a (P-59) reset a0, d, e, f, l, m and n to measured + 5 % (`docs/measures/baseline.md`, "After
// G7a"); a's and c's measured + 5 % would be above their ceilings, which are kept.
pub const CEILING_CLOSE_LARGE: u128 = 6475083;
pub const CEILING_WORST_CASE: u128 = 7221415;
pub const CEILING_FOREST: u128 = 9975845;
pub const CEILING_FOREST_WORST: u128 = 20489005;
// g, i, k: a surrender runs in `Daily` since D-24 (no library call); every game over makes one
// external call to `Setup.report` (D-24, `docs/measures/baseline.md`, "After D-21/24").
// g to l: a Daily game over records its score in `Economy` (P8 E3): the economy read (from
// `Account` then, from `Setup.wiring` since D-25 E) and `Economy.record` add about 1.46M (1.11M on
// i). D-20 took the ranking out of g, k and l, and h (the closing move that did not rank) and j
// (the `tournament` view) out with it; the ceilings are those set when the ranking was there
// (`docs/measures/baseline.md`, "After D-20").
pub const CEILING_CLOSING_IN_DAY: u128 = 4227720;
// i: raised at D-24 to measured + 5 % (2,712,368; CORE's decision, reversed if the PM asks for
// savings): the external `Setup.report` call at game over that D-24 chose costs +181,280 over D-20
// (2,531,088).
pub const CEILING_CLOSING_AFTER: u128 = 3746925;
pub const CEILING_CLOSING_FULL_REPORT: u128 = 4785911;
pub const CEILING_GAME_OVER_ON_BUILD: u128 = 8028458;
// s: the game over on the last `discard` (D-24: measured 3,360,103 + 5 %; no figure before D-24).
pub const CEILING_GAME_OVER_ON_DISCARD: u128 = 4660781;
// m, n: spawns (P8 E3); o (the Tutorial spawn) left with the Tutorial (D-21). A Daily spawn pays
// `Economy.purchase` (swap, burn, Vault). G1 cut the deck walk of the spawn (about 32M). D-31: the
// margin is paid to the Vault in USDC (`approve`, `Vault.pay`) instead of a PAVED transfer, and
// the swap is the burn quote's only: measured + 5 % again (as z7, z8 and z10).
pub const CEILING_SPAWN_DAILY: u128 = 20128866;
pub const CEILING_SPAWN_DAILY_REFERRED: u128 = 21068479;
// t to w: the Vault, vPAVED (P-56), each call by a holder who delegated to themselves (the votes'
// checkpoints included), after a paid spawn (its margin paid to the holders in USDC, D-31). Since
// D-31 every balance change settles the USDC reward of both sides first (as Nums' Vault): measured
// + 5 % again.
pub const CEILING_VAULT_DEPOSIT: u128 = 4180890;
pub const CEILING_VAULT_REDEEM: u128 = 4131840;
pub const CEILING_VAULT_WITHDRAW: u128 = 5822890;
pub const CEILING_VAULT_TRANSFER: u128 = 2239589;
// w2: the claim (D-31), measured + 5 %.
pub const CEILING_VAULT_CLAIM: u128 = 2008713;
// Cobbles v1, part 1 (P-61): every paid game over writes Setup's ledger (the day's and the
// account's slots, and the week's from week 0 on), so g, i, k, l and s are reset to measured + 5 %
// (`docs/measures/baseline.md`, "After cobbles v1, part 1"): +645,916 each, +722,746 on k. x and y
// are g and k in a week (+940,298 on x); z1 to z6, the claims, the free spawn and a free game over.
pub const CEILING_CLOSING_IN_A_WEEK: u128 = 4538712;
pub const CEILING_FULL_REPORT_IN_A_WEEK: u128 = 5148278;
// #1182 (A4): measured 1023086: the claim's call to the purse, or the level's to `Missions`.
pub const CEILING_CLAIM_QUEST: u128 = 1138535;
// #1182 (A4): measured 934796: the claim's call to the purse, or the level's to `Missions`.
pub const CEILING_CLAIM_ACHIEVEMENT: u128 = 981536;
// #1191 (B7): z1, z3, z4 and z6 measured again (1,084,319, 2,526,724, 1,599,999, 2,006,988;
// +25,426, +148,386, +115,566, +72,835 on main): a credit reads the deployment's `challenge_off`
// and counts the list through the milestones' `count_done`; a free game over is reported through
// the `Herald` (its entries built in `Missions`). Reset to measured + 5 %.
pub const CEILING_CLAIM_DAILY_CREDIT: u128 = 2653061;
pub const CEILING_CLAIM_WEEKLY_CREDIT: u128 = 1679999;
pub const CEILING_SPAWN_FREE: u128 = 8937440;
pub const CEILING_FREE_GAME_OVER: u128 = 2107338;
// Cobbles v1, part 2 (P-61): z7 and z8, `buy_pack` with no referrer and with one; z9, `set_pack`
// (measured + 5 %, `docs/measures/baseline.md`, "After cobbles v1, part 2").
pub const CEILING_BUY_PACK: u128 = 11582624;
pub const CEILING_BUY_PACK_REFERRED: u128 = 12499757;
pub const CEILING_SET_PACK: u128 = 327873;
// Cobbles v1, part 3 (P-61): z10, `buy_pack` as the first sale of a block; z11 `buy_skin`, z12 and
// z13 `set_skins` (1 and 19 changes), z14 `set_skin_price` (measured + 5 %,
// `docs/measures/baseline.md`, "After cobbles v1, part 3").
pub const CEILING_BUY_PACK_FIRST_OF_BLOCK: u128 = 11897824;
// #1182 (A4): measured 832679: the claim's call to the purse, or the level's to `Missions`.
pub const CEILING_BUY_SKIN: u128 = 874313;
pub const CEILING_SET_SKINS_1: u128 = 479549;
pub const CEILING_SET_SKINS_19: u128 = 2789690;
pub const CEILING_SET_SKIN_PRICE: u128 = 317636;
// VRF-DRAWS (#638): z15, one draw of `DrawableComponent` in the test harness over the devnet mock
// (the consumer's side: the one-draw check, the provider's consume count, the salt, the provider's
// call, the count). Cartridge's
// part of a real draw (`submit_random`'s proof check, `assert_consumed`) is measured on Sepolia
// (`docs/architecture/vrf-draws.md`, section 6). Measured in CI 986,461, + 5 % (599,559 before the
// first-consume check and the mock's count of the transaction's consumes, two slots written).
pub const CEILING_VRF_DRAW: u128 = 1035785;
// z16 to z21: the matchmaker's calls (#639, `docs/architecture/matchmaker.md`): measured on the VPS
// (snforge 0.64.0, test profile) + 5 %, rounded up; measured again after the split into components
// (MATCHMAKER-CROWNS, section 11: separate slots per piece, the buckets' events). LEAGUES (#644):
// z17, z18 and z20 measured again (+ 5 %): a draw reads the season clock and rolls both villages,
// a settlement rolls them, records the leagues and reports the PvP missions to `Setup`
// (`report_pvp`, +1.5M on z20). PVP-ATTACKS (#643): z19 and z20 measured again (+ 5 %): the start
// holds the attacker's 0-star cost (`CrownsHeld`, its bucket followed), the settlement gives it
// back first (`CrownsReleased`) and each season roll reads the hold (z19 4,628,847, z20 4,996,496).
pub const CEILING_MM_JOIN: u128 = 908127;
pub const CEILING_MM_SEARCH: u128 = 2922327;
pub const CEILING_MM_NEXT: u128 = 3517780;
pub const CEILING_MM_START: u128 = 4860290;
// #1190 (B6): z20 and z32 measured again (6,198,616 and 7,624,132): a win's settlement grants the
// spoils in `Account` (one call) and reports through `Missions.report_outcome` (`Herald`).
pub const CEILING_MM_SETTLE: u128 = 7006511;
pub const CEILING_MM_RELEASE: u128 = 2091957;
// XP-LEVEL (#641): every game over credits its XP in the account write it already made, with one
// `XpGained` (+128,110 on g, i, l, s, x and z6, +148,710 on k and y); every call that reads the
// account unpacks the XP too (+17,660 on z1, z3, z4, z7, z8, z10, z11). The ceilings that still
// hold are kept; z6 is reset to measured + 5 %, and z5 too: a spawn's seed follows `Challenge`'s
// address, which follows `Setup`'s class hash, so any change of `Setup` moves m, n and z5 (here
// +416,653 on m and n, under their ceilings). z22, `credit_xp` of a PvP attack (`grant` since
// #1185), and z23, the `player_level` view, measured + 5 % (`docs/measures/baseline.md`, "After
// XP-LEVEL").
// #1182 (A4): measured 772338: the XP is `Missions`', one call from `Account` (PvP has no caller
// yet).
// XP v2 (#1185): a Challenge game over gives no XP (g, i, l, s, x, z6, k and y lose their
// `XpGained`; their ceilings hold). z22 and z22b, `ISpoils::grant` of an attack's XP without and
// with a level gained: the XP in `Account`'s purse slot, one read and one write, no call (A4's
// call to `Missions` for the XP is gone). Measured 467,658 each (test profile, snforge 0.64.0,
// the grant alone on a deployed `Account`, the slot empty or holding cobbles alike) + 5 %. z23,
// the view, now one local read: measured 234,056 + 5 % (it was 427,408 with A4's call).
// Chests (#1187, B3): z22 and z22b grant no chest, yet measured 496,538 (469,638 on the same
// branch with the chest's grant taken out of `ISpoils::grant`): the chest's code in `Account`
// moves the grant's cost even when rank 0 returns at once (a non-inlined queue, or a gas
// withdrawal at its head, gave the same figure to 1 %). Reset to measured + 5 %.
pub const CEILING_GRANT: u128 = 521365;
pub const CEILING_GRANT_LEVEL_UP: u128 = 521365;
pub const CEILING_PLAYER_LEVEL: u128 = 245759;
// z46 to z49: the inventory, the Town Hall and the layout slots (#1186, B2, 2026-12-02, test
// profile), measured + 5 %: found 1,057,037, upgrade_town_hall 482,856, buy_layout_slot 446,952,
// estate 266,569.
pub const CEILING_FOUND: u128 = 1109889;
pub const CEILING_UPGRADE_TOWN_HALL: u128 = 506999;
pub const CEILING_BUY_LAYOUT_SLOT: u128 = 469300;
pub const CEILING_ESTATE: u128 = 279898;
// z52 to z59: the chests (#1187, B3, 2026-12-03, test profile, snforge 0.64.0), measured + 5 %:
// grant with a chest 873,615, open basic 1,736,089, rare 1,935,110, epic 2,228,523 (the VRF
// mock's draw included), claim 774,516; `Account.set_vrf_provider` 270,350, the `chests` view
// 232,664, `vrf_provider` 130,370. The openings move by up to 200,000 with the layout of
// `Account`'s code (`village-rewards.md`, section 9).
pub const CEILING_GRANT_CHEST: u128 = 917296;
pub const CEILING_OPEN_BASIC: u128 = 1822894;
// #1191 (B7): z54 and z55 measured 2,159,867 and 2,509,305 (+258,230, +210,963 on main) with
// `Account`'s `IFacts` and `IFactsCredit` in the class: reset to measured + 5 % (`IFactsCredit`
// removed in round 4: the tutorial reads `Account`'s facts by the view).
pub const CEILING_OPEN_RARE: u128 = 2267861;
pub const CEILING_OPEN_EPIC: u128 = 2634771;
pub const CEILING_CLAIM_CHEST: u128 = 813242;
pub const CEILING_ACCOUNT_SET_VRF_PROVIDER: u128 = 283868;
pub const CEILING_CHESTS_VIEW: u128 = 244298;
pub const CEILING_ACCOUNT_VRF_PROVIDER: u128 = 136889;
// z60 to z62: the daily tile shop (#1188, B4, `docs/architecture/village-rewards.md`, section 11,
// 2026-12-03, test profile, snforge 0.64.0), measured + 5 %: buy_tile 902,368, the day's first
// 1,190,400, the `shop_offers` view 322,982, the draw alone 244,322 (a storage read 35,980).
pub const CEILING_BUY_TILE: u128 = 947487;
pub const CEILING_BUY_TILE_FIRST: u128 = 1249920;
pub const CEILING_SHOP_OFFERS_VIEW: u128 = 339132;
pub const CEILING_SHOP_OFFERS_DRAW: u128 = 256539;
// z63 to z67: the village's layouts (#1189, B5, `docs/architecture/village-v2.md`, section 10,
// 2026-12-03, test profile, snforge 0.64.0), measured + 5 %: save_layout of 8 tiles at 9 slots
// 52,456,284, 16 at 17 slots 89,668,415, 26 at 27 slots 147,825,940; activate_layout 285,970
// (348,240 since #1330, 2026-12-08: a later activation, its `joined` flag read); the active_layout
// view of 26 tiles 478,949.
pub const CEILING_SAVE_LAYOUT_9: u128 = 55079099;
pub const CEILING_SAVE_LAYOUT_17: u128 = 94151836;
pub const CEILING_SAVE_LAYOUT_27: u128 = 155217237;
pub const CEILING_ACTIVATE_LAYOUT: u128 = 365652;
// z89: the first activate_layout, which joins the village to Matchmaker's pool (#1330), 1,353,642
// measured + 5 % (2026-12-08, test profile, snforge 0.64.0).
pub const CEILING_FIRST_ACTIVATE_LAYOUT: u128 = 1421325;
pub const CEILING_ACTIVE_LAYOUT_VIEW: u128 = 502897;
// z68 to z71: the attack v2 (#1190, B6, `docs/architecture/pvp-attacks.md`, test profile, snforge
// 0.64.0), measured + 5 %: the start on a layout of 26 tiles (a Town Hall at level 10, a deck of
// 32), a move (a stop beside the Town Hall), the end (the 26th move of a deck of 26, with
// `Matchmaker.settle`, the spoils and the report), and a surrender: 26,127,222, 7,729,529,
// 15,654,996 and 3,118,820 (2026-12-03).
pub const CEILING_ARENA_START: u128 = 27433584;
pub const CEILING_ARENA_MOVE: u128 = 8116006;
pub const CEILING_ARENA_END: u128 = 16437746;
pub const CEILING_ARENA_SURRENDER: u128 = 3770758;
// CHALLENGE-VRF (#645): z24, a move with nothing left to queue; z25, the move that fills the queue
// of a game spawned before #645; z26, `set_vrf_provider` (measured + 5 %).
pub const CEILING_MOVE_WITHOUT_DRAW: u128 = 4868005;
pub const CEILING_MOVE_FILLS_THE_QUEUE: u128 = 6523483;
pub const CEILING_SET_VRF_PROVIDER: u128 = 285758;
// z27 to z31: the avatar on chain (#627, `docs/architecture/avatar-chain.md`), ten parts in use:
// `set_item`, `buy_avatar_item` (`Setup.spend_cobbles` included), `set_avatar` with ten free and
// ten owned parts, and the `items` view of a part of 17 items. Measured in CI (the `Test game` job
// of PR #675, run 39650025352, snforge 0.64.0, test profile) + 5 %, rounded up.
pub const CEILING_AVATAR_SET_ITEM: u128 = 739997;
pub const CEILING_AVATAR_BUY: u128 = 1240642;
pub const CEILING_AVATAR_SET_FREE: u128 = 1440201;
pub const CEILING_AVATAR_SET_OWNED: u128 = 2604158;
pub const CEILING_AVATAR_ITEMS: u128 = 2512748;
// z44 and z45: the player's name (PLAYER-RENAME): a first `rename`, free, and a later one of 15
// characters with spaces, paid: the UTF-8 check and the key (`avatar::name`), the name's ByteArray
// stored, the key left freed, the new one held, the count, and `Setup.spend_cobbles`. Measured on
// the Mac (snforge 0.64.0, test profile; L2 gas does not depend on the machine) + 5 %, rounded up.
pub const CEILING_AVATAR_RENAME_FREE: u128 = 3645510;
pub const CEILING_AVATAR_RENAME_PAID: u128 = 4860068;
// z32 and z33: leagues and seasons (#644, `docs/architecture/leagues.md`): a settlement across a
// season's end (both villages rolled, reset and paid, the missions reported) and `close_season`
// with a reward and a reset. Measured on the VPS (snforge 0.64.0, test profile) + 5 %, rounded up.
// PVP-ATTACKS (#643): z32 measured again (6,140,608): the hold given back first, read by both
// rolls.
pub const CEILING_MM_SETTLE_SEASON_END: u128 = 8506033;
// z34 to z42: every other new call of LEAGUES, measured alone (+ 5 %; z32 to z35 and z38 again
// after the calendar seasons, whose table of 200 events a binary search reads): the season clock
// set, the views `current_season`, `season_clock`, `league_record`, `league`, and `Setup`'s
// `credit_league`, `report_pvp`, `pvp_progress` and `claim_quest` of a PvP mission.
pub const CEILING_MM_SET_SEASON_CLOCK: u128 = 684327;
pub const CEILING_MM_CURRENT_SEASON: u128 = 633875;
pub const CEILING_MM_SEASON_CLOCK: u128 = 136574;
pub const CEILING_MM_SEASON_START: u128 = 483021;
pub const CEILING_MM_LEAGUE_RECORD: u128 = 172165;
// PVP-ATTACKS (#643, review 1): z38 measured again (1,145,056): the view reads the attacker's hold,
// which the roll counts.
pub const CEILING_MM_LEAGUE: u128 = 1202309;
// #1182 (A4): measured 610623: the claim's call to the purse, or the level's to `Missions`.
// #1188 (B4): measured 646,430 (+11,294 on main): the purse's `shop` field, packed and unpacked
// with every write of the slot. Reset to measured + 5 %.
pub const CEILING_CREDIT_LEAGUE: u128 = 678752;
// #1190 (B6): z40 measured again (1,121,339): `report_outcome` (`Herald`) reads the two league
// groups it carries. #1191 (B7): measured 1,288,224 (+166,885): an attack's report reads the
// player's tutorial slot, and the first one writes its steps 3 and 4 there (once in a life; z20,
// z32, z70 and z71 carry the same, z71 reset to measured + 5 %). Then measured 1,595,590: the
// report reads the day's and the week's live quests (`live`) and counts the quests it completes
// (#1191, the milestones' tally); z20, z32 and z71 reset to measured + 5 % with it (6,672,867,
// 8,100,983, 3,591,198), y too (4,903,121: the week's live quests read by a Challenge report).
pub const CEILING_REPORT_PVP: u128 = 1675370;
pub const CEILING_PVP_PROGRESS: u128 = 207493;
// #1182 (A4): measured 1670926: the claim's call to the purse, or the level's to `Missions`.
pub const CEILING_CLAIM_PVP_QUEST: u128 = 1754473;
// #1182 (A4): measured 2126388: the claim's call to the purse, or the level's to `Missions`.
pub const CEILING_MM_CLOSE_SEASON: u128 = 2232708;
// VILLAGE-REWARDS (#642, `docs/architecture/village-rewards.md`): every game over reads `Setup`'s
// `rewards` to grant a village reward (none is set here: +48,580 on g, i and k, +48,980 on x), and
// `buy_skin` reads the skin's minimum tier (+66,430 on z11). Measured on the VPS against main the
// same way (snforge 0.64.0, test profile); those five ceilings are reset to measured + 5 %.
// `Rewards` left with #1187 (B3): the chests are `Account`'s, z52 to z56 below.
// SCHEDULABLE (#1183): the calendar's reads on a host that embeds the component, by a call (the
// call's own cost included; `owner`, a call and one felt read, gives that base). Every read is one
// felt; before the switch it decodes the schedule in force, after it the next one. Measured on the
// VPS (snforge 0.64.0, test profile, 2026-12-02): s0 128,970, s1 255,270, s2 275,320, s3 255,270,
// s4 838,530, s5 275,320, s6 135,620, s7 313,980; + 5 %, rounded up. Release profile: s0 103,110,
// s1 150,310, s2 155,420, s3 150,310, s4 364,280, s5 155,420, s6 109,500, s7 159,770. The release
// build of the whole package does not fit the VPS's 15 GB scope, so the release figures were
// measured on a package of the same sources alone (`schedule/`, `Ownable`, `Schedulable`,
// `ScheduleHost`, these tests); its test-profile figures are this file's less 5,800 on every read.
// The alternative of the issue (one schedule a felt, a change refused while a period is open) is
// compared in `docs/architecture/contracts-v2.md`, section 9.
pub const CEILING_SCHEDULE_BASE: u128 = 135419;
pub const CEILING_SCHEDULE_PERIOD_AT: u128 = 268034;
pub const CEILING_SCHEDULE_PHASE_AT: u128 = 289086;
pub const CEILING_SCHEDULE_PERIOD_AT_SWITCHED: u128 = 268034;
pub const CEILING_SCHEDULE_PHASE_AT_SWITCHED: u128 = 289086;
pub const CEILING_SCHEDULE_VIEW: u128 = 142401;
pub const CEILING_SCHEDULE_CLOCK_AT: u128 = 329679;
pub const CEILING_SCHEDULE_SET: u128 = 880457;
/// Monday 1970-01-12 00:00 UTC: the start of week 1 of the cobbles' calendar.
pub const WEEK_1: u64 = 950400;
// p, q, r (sponsor, claim, reclaim) left with the prize (D-20).
// A2 (#1180): the engine as one class, through the host of the tests (`EngineHostMock`), one
// library call per entry point; the move draws in the engine (`MoveRandom::Drawn`). Measured on the
// test profile + 5 %, rounded up; the release figures are in `docs/architecture/class-headroom.md`.
pub const CEILING_ENGINE_START: u128 = 6976370;
pub const CEILING_ENGINE_SIMPLE_MOVE: u128 = 6414933;
pub const CEILING_ENGINE_DISCARD: u128 = 2559458;
pub const CEILING_ENGINE_FINISH: u128 = 1158757;
pub const CEILING_ENGINE_REPLAY_38: u128 = 168026127;
pub const CEILING_ENGINE_REPLAY_ONE_MOVE: u128 = 5663296;
// z50 and z51 (#1211, A7): `set_engine_class` of `Challenge` and of `Story`, by the owner: the
// class's `version` by library call, the slot written, `EngineClassSet`. Measured (test profile,
// snforge 0.64.0: 379,430 and 381,730; release 292,360 and 292,860) + 5 %, rounded up.
pub const CEILING_CHALLENGE_SET_ENGINE_CLASS: u128 = 398402;
pub const CEILING_STORY_SET_ENGINE_CLASS: u128 = 400817;

// The scores of the forest scenarios after their last move, checked against the oracle's walks by
// `src/tests/differential.cairo` (D-18b).
pub const SCORE_E: u32 = 767;
pub const SCORE_F: u32 = 5618;

#[derive(Drop)]
struct Scenario {
    systems: Systems,
    store: TestStore,
    game_id: u32,
    player_id: felt252,
}

#[generate_trait]
impl ScenarioImpl of ScenarioTrait {
    /// A Challenge game of `PLAYER`, spawned on the VRF mock (#645): the plans are forced, and
    /// each build that leaves a tile to queue draws it from the mock (`MockVrfProvider`), which the
    /// figures below include. Before #645 the game spawned on the day seed (`DaySeed`, removed),
    /// whose draws read the seed.
    fn new() -> Scenario {
        let (store, systems, context) = setup::spawn_game(Mode::None);
        let game_id = systems.challenge.spawn(1, Zero::zero(), 0);
        Scenario { systems, store, game_id, player_id: context.player_id }
    }

    /// Overwrites the plan of the tile held by the builder, then builds it. Returns the L2 gas
    /// consumed by the `build` call alone.
    fn build(self: @Scenario, plan: Plan, orientation: Orientation, x: u32, y: u32) -> u128 {
        let game = self.store.game(*self.game_id);
        let builder = self.store.builder(game, *self.player_id);
        let mut tile = self.store.tile(game, builder.tile_id);
        tile.plan = plan.into();
        self.store.set_tile(tile);

        // [Info] A transaction of its own (`setup::next_tx`), outside the measure
        next_tx();
        let before = get_available_gas();
        self.systems.challenge.dispatcher().build(*self.game_id, orientation, x, y);
        let after = get_available_gas();
        before - after
    }

    /// Builds a tile, the gas not kept.
    fn step(self: @Scenario, plan: Plan, orientation: Orientation, x: u32, y: u32) {
        self.build(plan, orientation, x, y);
    }
}

// #1191 (B7, test profile, snforge 0.64.0), measured + 5 %: z72 `claim_milestone` of a day,
// z73 of a week (its 3 weeklies and the PvP sums), z74 `claim_tutorial_step` that reads a fact
// by a view (`Account`'s, then the purse: two calls, the most a step's claim makes), z75 one whose
// facts are known (one call, the purse), z76 `list_quest`, z77 a week's bonus Cobbles with no
// `Challenge`. Measured 955,678, 803,179, 2,045,776, 1,607,131, 1,578,810 and 1,469,906: a
// milestone's claim reads its period's one slot (`MilestoneComponent`); z72 also writes the
// tutorial's slot for the first time (step 7), z74 too. Round 2 (the slot reused by the next
// period, carrying it; the live quests one felt a kind, carrying their period): z72 970,935, z73
// 818,436, z76 1,544,720, z78 2,858,491, z79 4,554,117, under their ceilings. Round 4 (one view a
// tutorial claim, `Account`'s by `IFacts`; one write of the slot): z74 1,933,795, z75 1,601,001.
// Round 5 (every unknown fact read, `Account`'s view and credit at one address read once): z74
// 1,892,145, z75 1,606,571.
pub const CEILING_CLAIM_MILESTONE_DAY: u128 = 1003462;
pub const CEILING_CLAIM_MILESTONE_WEEK: u128 = 843338;
pub const CEILING_TUTORIAL_TWO_CALLS: u128 = 2148065;
pub const CEILING_TUTORIAL_ONE_CALL: u128 = 1687488;
pub const CEILING_LIST_QUEST: u128 = 1657751;
// #1191 (B7, test profile): z78 and z79, `Missions.report_outcome` of a Challenge game over (the
// `Herald`, mode 2) with its period's live quests known (warm) and to compute (cold, the period's
// first report); z80 to z88, every other new entry point and view: `set_village`, `village`,
// `set_challenge_off`, `challenge_off`, `tutorial`, `milestones`, `Account.facts`,
// `Village.facts` (z87, `Account.credit_facts`, removed in round 4). Measured + 5 %.
pub const CEILING_HERALD_CHALLENGE_WARM: u128 = 2976531;
pub const CEILING_HERALD_CHALLENGE_COLD: u128 = 4742039;
pub const CEILING_SET_VILLAGE: u128 = 314622;
pub const CEILING_VILLAGE_VIEW: u128 = 135419;
pub const CEILING_SET_CHALLENGE_OFF: u128 = 284172;
pub const CEILING_CHALLENGE_OFF_VIEW: u128 = 133938;
pub const CEILING_TUTORIAL_VIEW: u128 = 162407;
// Then measured 191,420 (#1191 round 2: the slot is the kind's one, keyed `(player_id, kind)` and
// carrying its period, which the view compares): reset to measured + 5 %.
pub const CEILING_MILESTONES_VIEW: u128 = 200991;
pub const CEILING_ACCOUNT_FACTS: u128 = 349592;
pub const CEILING_VILLAGE_FACTS: u128 = 143966;
// #1191 round 5 (test profile): z89, a tutorial step's claim that knows none of its facts
// (`Village`'s view, `Account`'s view and the credit, the purse's address read once): the three
// calls a player's first claim of a step from 5 on makes once in a life. Measured + 5 %.
// Measured 2,100,576.
pub const CEILING_TUTORIAL_THREE_CALLS: u128 = 2205604;
pub const CEILING_WEEKLY_BONUS: u128 = 1543402;
// #1192 (B8), test profile: z90 to z92, `Story.submit_run` of Tutorial level 1 (2 tiles, 321) on
// `Engine` and `Account`: its first 3 stars (one grant: 15 XP and a basic chest queued), a run that
// gains no star (no call), and the star gained without a chest (one grant, XP only); z93
// `set_account`. Measured 13,340,192, 12,117,563, 12,969,595 and 280,150; + 5 %, rounded up.
pub const CEILING_STORY_RUN_CHEST: u128 = 14007202;
pub const CEILING_STORY_RUN_NO_STAR: u128 = 12723442;
pub const CEILING_STORY_RUN_XP: u128 = 13618075;
pub const CEILING_STORY_SET_ACCOUNT: u128 = 294158;

fn report(name: ByteArray, gas: u128, ceiling: u128) {
    println!("GAS {}: {}", name, gas);
    assert(gas <= ceiling, 'Gas: above ceiling');
}

/// a0. Open simple move: a road tile east of the starter tile; it closes nothing.
#[test]
fn test_gas_a0_open_simple_move() {
    let s = ScenarioTrait::new();
    let gas = s.build(Plan::RFFFRFFFR, Orientation::North, CENTER + 1, CENTER);
    report("a0_open_simple_move", gas, CEILING_OPEN);
}

/// a. Simple move that closes a 2-tile city: the new tile's S cap meets the starter's N cap. Since
/// D-18 the city scores (before, it scored only with a character in it, none here).
#[test]
fn test_gas_a_simple_move() {
    let s = ScenarioTrait::new();
    let gas = s.build(Plan::FFCFFFCFF, Orientation::North, CENTER, CENTER + 1);
    report("a_simple_move", gas, CEILING_SIMPLE);
}

/// c. Closes a 6-tile city (scoring included; before D-18 a character on it was recovered too).
///
/// starter (cap N) - corridor - corridor - corridor - corner - cap, going north then east.
#[test]
fn test_gas_c_close_large_city() {
    let s = ScenarioTrait::new();
    s.step(Plan::CFFFCFFFC, Orientation::East, CENTER, CENTER + 1);
    s.step(Plan::CFFFCFFFC, Orientation::East, CENTER, CENTER + 2);
    s.step(Plan::CFFFCFFFC, Orientation::East, CENTER, CENTER + 3);
    s.step(Plan::FFFFCCCFF, Orientation::North, CENTER, CENTER + 4);
    // The cap closes the city: it scores.
    let gas = s.build(Plan::FFFFFFCFF, Orientation::East, CENTER + 1, CENTER + 4);
    let game = s.store.game(s.game_id);
    assert(game.score > 0, 'Gas: city not scored');
    report("c_close_large_city", gas, CEILING_CLOSE_LARGE);
}

/// d. Worst case of the walks of P0: the last tile of a 12-tile city tree (placed with a character
/// before D-18).
///
/// The city is a tree rooted on the starter tile: two corridors and a T-junction going north, then
/// two arms of four and three tiles that stay open until the last move. The last tile (a cap)
/// closes the second arm and therefore the whole tree. Under P0's walks this move walked the 11
/// existing tiles for the conflict check and the 12 of the closed tree for the assessment; under
/// the structure state it is a counter reaching 0 and one `Scored`.
#[test]
fn test_gas_d_worst_case() {
    let s = ScenarioTrait::new();
    // [Spine] going north from the starter tile, ending on a T-junction
    s.step(Plan::CFFFCFFFC, Orientation::East, CENTER, CENTER + 1);
    s.step(Plan::CFFFCFFFC, Orientation::East, CENTER, CENTER + 2);
    s.step(Plan::CCCCCFFFC, Orientation::South, CENTER, CENTER + 3);
    // [West arm] corridor, corner, corner, cap
    s.step(Plan::CFFFCFFFC, Orientation::North, CENTER - 1, CENTER + 3);
    s.step(Plan::FFFFCCCFF, Orientation::North, CENTER - 2, CENTER + 3);
    s.step(Plan::FFFFCCCFF, Orientation::South, CENTER - 2, CENTER + 2);
    s.step(Plan::FFFFFFCFF, Orientation::West, CENTER - 3, CENTER + 2);
    // [East arm] corner, corner, corner, then the closing cap
    s.step(Plan::FFFFCCCFF, Orientation::South, CENTER + 1, CENTER + 3);
    s.step(Plan::FFFFCCCFF, Orientation::North, CENTER + 1, CENTER + 4);
    s.step(Plan::FFFFCCCFF, Orientation::East, CENTER + 2, CENTER + 4);
    let gas = s.build(Plan::FFFFFFCFF, Orientation::South, CENTER + 2, CENTER + 3);
    let game = s.store.game(s.game_id);
    assert(game.score > 0, 'Gas: tree not scored');
    report("d_worst_case", gas, CEILING_WORST_CASE);
}

/// e. Closes a forest of 4 tiles (the forest scan included).
///
/// Four road curves under the starter close a loop of road around one corner; their inner corners
/// are one forest. The fourth curve closes the loop of road and the forest: the golden
/// `daily_forest_woodsman_ring` (its expected score comes from the oracle). Before D-18 a Woodsman
/// waited on the first curve; the same move without it is scenario e0 of `baseline.md`, whose
/// figure before D-18 is measured on the frozen class (`src/tests/e2e/upgrade_d18.cairo`): without
/// a forest character nothing was scanned. Since D-18 every forest closure is scanned, so e is the
/// figure of both.
#[test]
fn test_gas_e_close_forest() {
    let s = ScenarioTrait::new();
    s.step(Plan::RFRFFFFFR, Orientation::South, CENTER, CENTER - 1);
    s.step(Plan::RFRFFFFFR, Orientation::West, CENTER + 1, CENTER - 1);
    s.step(Plan::RFRFFFFFR, Orientation::North, CENTER + 1, CENTER - 2);
    let gas = s.build(Plan::RFRFFFFFR, Orientation::East, CENTER, CENTER - 2);
    let game = s.store.game(s.game_id);
    assert(game.score == SCORE_E, 'Gas: forest not scored');
    report("e_close_forest", gas, CEILING_FOREST);
}

/// f. Worst forest scan we can build: the last tile closes a forest of 16 nodes inside a loop of 12
/// road tiles (before D-18, a Woodsman waited on it).
///
/// The starter tile is the top edge of the loop (its south forest is the inside). The loop goes
/// east along the top, down the right column, west along the bottom, up the left column; four
/// wonder tiles (`WFFFFFFFF`, every edge forest) fill the 2 x 2 inside. The last tile is the
/// top-left curve: it closes the loop of road and the forest, and the scan walks the 16 nodes (the
/// four wonder tiles, the eight inner sides of the straights, the four inner corners), every tile
/// of the inside read from its position.
///
/// ```text
///   y=0    curve*  starter  straight  curve
///   y=-1   straight  wonder  wonder   straight
///   y=-2   straight  wonder  wonder   straight
///   y=-3   curve   straight  straight curve        (* the last tile)
///          x=-1    x=0      x=1       x=2
/// ```
#[test]
fn test_gas_f_worst_forest_scan() {
    let s = ScenarioTrait::new();
    let straight = Plan::RFFFRFFFR;
    let curve = Plan::RFRFFFFFR;
    // [Top and right]
    s.step(straight, Orientation::North, CENTER + 1, CENTER);
    s.step(curve, Orientation::West, CENTER + 2, CENTER);
    s.step(straight, Orientation::East, CENTER + 2, CENTER - 1);
    s.step(straight, Orientation::East, CENTER + 2, CENTER - 2);
    s.step(curve, Orientation::North, CENTER + 2, CENTER - 3);
    // [Bottom and left]
    s.step(straight, Orientation::North, CENTER + 1, CENTER - 3);
    s.step(straight, Orientation::North, CENTER, CENTER - 3);
    s.step(curve, Orientation::East, CENTER - 1, CENTER - 3);
    s.step(straight, Orientation::East, CENTER - 1, CENTER - 2);
    s.step(straight, Orientation::East, CENTER - 1, CENTER - 1);
    // [Inside] the four wonders
    s.step(Plan::WFFFFFFFF, Orientation::North, CENTER, CENTER - 1);
    s.step(Plan::WFFFFFFFF, Orientation::North, CENTER + 1, CENTER - 1);
    s.step(Plan::WFFFFFFFF, Orientation::North, CENTER, CENTER - 2);
    s.step(Plan::WFFFFFFFF, Orientation::North, CENTER + 1, CENTER - 2);
    // [Last tile] the top-left curve closes the loop and the forest
    let gas = s.build(curve, Orientation::South, CENTER - 1, CENTER);
    let game = s.store.game(s.game_id);
    // The game scores exactly this (the oracle's figure, `differential.cairo`)
    assert_eq!(game.score, SCORE_F);
    println!("SCORE f_worst_forest_scan: {}", game.score);
    report("f_worst_forest_scan", gas, CEILING_FOREST_WORST);
}

/// The closing moves (P6, then D-20). A closing move (`surrender` of a game of score 1379, a 6-tile
/// city closed) ends the game in its day, which writes its `GameEnd`. Each figure is the L2 gas of
/// one external call, read right before and right after it. Until D-20 the closing move also
/// ranked the game on chain (g: rank 1, h: not placed); since D-20 nothing ranks, so g is the one
/// closing move in its day and h, the same move, is gone.
/// The game of scenario c, one tile later: a 6-tile city closed and scored, the game not over.
fn scored_game() -> Scenario {
    let s = ScenarioTrait::new();
    s.step(Plan::CFFFCFFFC, Orientation::East, CENTER, CENTER + 1);
    s.step(Plan::CFFFCFFFC, Orientation::East, CENTER, CENTER + 2);
    s.step(Plan::CFFFCFFFC, Orientation::East, CENTER, CENTER + 3);
    s.step(Plan::FFFFCCCFF, Orientation::North, CENTER, CENTER + 4);
    s.step(Plan::FFFFFFCFF, Orientation::East, CENTER + 1, CENTER + 4);
    s
}

fn surrender(s: @Scenario) -> u128 {
    // [Info] A transaction of its own (`setup::next_tx`), outside the measure
    next_tx();
    let before = get_available_gas();
    s.systems.challenge.dispatcher().surrender(*s.game_id);
    let after = get_available_gas();
    before - after
}

/// g. Closing move in its day: the game gets its day id and end time (rank 1 before D-20).
#[test]
fn test_gas_g_closing_move_in_its_day() {
    let s = scored_game();
    let gas = surrender(@s);
    let game = s.store.game(s.game_id);
    // [Info] The scenario runs on day 0 (time 0), so its day id is 0 here too
    assert(game.is_over() && game.score == 1379, 'Gas: not over');
    report("g_closing_move_in_its_day", gas, CEILING_CLOSING_IN_DAY);
}

/// x. g's closing move in a week (cobbles v1, P-61): the game spawned and ended on Monday
/// 1970-01-12 (`WEEK_1`, the start of week 1), so the report writes the day's, the week's and the
/// account's slots of `Setup`'s ledger. g runs at time 0, before week 0 starts (345,600), so its
/// report has no week to write.
#[test]
fn test_gas_x_closing_move_in_a_week() {
    start_cheat_block_timestamp_global(WEEK_1);
    let s = scored_game();
    let gas = surrender(@s);
    assert(s.store.game(s.game_id).is_over(), 'Gas: not over');
    report("x_closing_move_in_a_week", gas, CEILING_CLOSING_IN_A_WEEK);
}

/// i. Game over after its day closed: it gets no day id and no `GameEnd`.
#[test]
fn test_gas_i_closing_move_after_its_day() {
    let s = scored_game();
    let game = s.store.game(s.game_id);
    start_cheat_block_timestamp_global(game.start_time + constants::CHALLENGE_DURATION + 1);
    let gas = surrender(@s);
    assert(s.store.game(s.game_id).day_id == 0, 'Gas: in a day');
    report("i_closing_move_after_its_day", gas, CEILING_CLOSING_AFTER);
}

/// l. Game over on the last `build`: the game of scenario c with its tile limit cut to the tiles
/// drawn, then an open road east of the starter tile (the move of a0). The game ends in its day,
/// inside `Daily`, then one external call to `Setup.report` (D-24).
#[test]
fn test_gas_l_game_over_on_build() {
    let s = scored_game();
    let mut game = s.store.game(s.game_id);
    game.tile_limit = game.tile_count.try_into().unwrap();
    s.store.set_game(game);
    let gas = s.build(Plan::RFFFRFFFR, Orientation::North, CENTER + 1, CENTER);
    assert(s.store.game(s.game_id).is_over(), 'Gas: not over');
    report("l_game_over_on_build", gas, CEILING_GAME_OVER_ON_BUILD);
}

/// s. Game over on the last `discard`: the game of scenario c with its tile limit cut to the tiles
/// drawn, then a discard of the tile in hand. The game ends in its day and reports.
#[test]
fn test_gas_s_game_over_on_discard() {
    let s = scored_game();
    let mut game = s.store.game(s.game_id);
    game.tile_limit = game.tile_count.try_into().unwrap();
    s.store.set_game(game);
    // [Info] A transaction of its own (`setup::next_tx`), outside the measure
    next_tx();
    let before = get_available_gas();
    s.systems.challenge.dispatcher().discard(s.game_id);
    let after = get_available_gas();
    assert(s.store.game(s.game_id).is_over(), 'Gas: not over');
    report("s_game_over_on_discard", before - after, CEILING_GAME_OVER_ON_DISCARD);
}

/// k. Closing move with the largest report (P7): a high score and every counter non-zero, so 4
/// entries go to the quests and 5 to the achievements (6 before D-20, with task 9 for rank 1).
#[test]
fn test_gas_k_closing_move_full_report() {
    let s = scored_game();
    let mut game = s.store.game(s.game_id);
    game.score = 4500;
    game.counts = GameImpl::counts_of(20, 5, 3, 4);
    s.store.set_game(game);
    let gas = surrender(@s);
    assert(s.store.game(s.game_id).score == 4500, 'Gas: score');
    report("k_closing_move_full_report", gas, CEILING_CLOSING_FULL_REPORT);
}

/// m. A Daily spawn at stake 1, no referrer: the wiring from `Setup` (one call, D-25 E), the game,
/// then the price from the player to `Economy` and its purchase (referral none, swap through the
/// router, burn, margin to the Vault, the terms). The second game of the day, so the day's prior is
/// already written.
#[test]
fn test_gas_m_spawn_daily() {
    let (_, systems, _) = setup::spawn_game(Mode::Challenge);
    // [Info] A transaction of its own (`setup::next_tx`), outside the measure
    next_tx();
    let before = get_available_gas();
    systems.challenge.dispatcher().spawn(1, core::num::traits::Zero::zero(), 0);
    let after = get_available_gas();
    report("m_spawn_daily", before - after, CEILING_SPAWN_DAILY);
}

/// n. A Daily spawn at stake 10 with a referrer (the referral transfer added to m; since D-25 E
/// no registration is read).
#[test]
fn test_gas_n_spawn_daily_referred() {
    let (_, systems, _) = setup::spawn_game(Mode::Challenge);
    // [Info] A transaction of its own (`setup::next_tx`), outside the measure
    next_tx();
    let before = get_available_gas();
    systems.challenge.dispatcher().spawn(10, ANYONE(), 0);
    let after = get_available_gas();
    report("n_spawn_daily_referred", before - after, CEILING_SPAWN_DAILY_REFERRED);
}

/// The Vault after a paid spawn, its owner delegated to themselves and holding 2,000 PAVED (from a
/// redeem of 2,000 shares) approved for the Vault. Returns the share, PAVED, and the owner cheated
/// as the caller of the Vault.
fn vault() -> (ERC4626ABIDispatcher, IERC20Dispatcher) {
    let (_, systems, _) = setup::spawn_game(Mode::Challenge);
    let addresses = systems.economy.addresses();
    let share = ERC4626ABIDispatcher { contract_address: addresses.vault };
    let paved = IERC20Dispatcher { contract_address: addresses.paved };
    start_cheat_caller_address(addresses.vault, OWNER());
    IVotesDispatcher { contract_address: addresses.vault }.delegate(OWNER());
    share.redeem(2_000 * PAVED, OWNER(), OWNER());
    start_cheat_caller_address(addresses.paved, OWNER());
    paved.approve(addresses.vault, 2_000 * PAVED);
    stop_cheat_caller_address(addresses.paved);
    (share, paved)
}

/// t. A deposit of 1,000 PAVED (ERC4626: the PAVED pulled, the shares minted, the votes' two
/// checkpoints moved).
#[test]
fn test_gas_t_vault_deposit() {
    let (share, _) = vault();
    let before = get_available_gas();
    share.deposit(1_000 * PAVED, OWNER());
    let after = get_available_gas();
    report("t_vault_deposit", before - after, CEILING_VAULT_DEPOSIT);
}

/// u. A redeem of 1,000 shares at the exit fee (the fee left in the Vault).
#[test]
fn test_gas_u_vault_redeem() {
    let (share, _) = vault();
    let before = get_available_gas();
    share.redeem(1_000 * PAVED, OWNER(), OWNER());
    let after = get_available_gas();
    report("u_vault_redeem", before - after, CEILING_VAULT_REDEEM);
}

/// v. A withdraw of 1,000 PAVED at the exit fee (its limit read first).
#[test]
fn test_gas_v_vault_withdraw() {
    let (share, _) = vault();
    let before = get_available_gas();
    share.withdraw(1_000 * PAVED, OWNER(), OWNER());
    let after = get_available_gas();
    report("v_vault_withdraw", before - after, CEILING_VAULT_WITHDRAW);
}

/// w. A transfer of 1,000 shares to an account that never held any (the votes move off the
/// owner's delegate).
#[test]
fn test_gas_w_vault_transfer() {
    let (share, _) = vault();
    let before = get_available_gas();
    share.transfer(ANYONE(), 1_000 * PAVED);
    let after = get_available_gas();
    report("w_vault_transfer", before - after, CEILING_VAULT_TRANSFER);
}

/// w2. The owner's claim of the USDC its stake earned from the paid spawn (D-31): the settlement,
/// the totals and the USDC transfer.
#[test]
fn test_gas_w2_vault_claim() {
    let (share, _) = vault();
    let vault = IVaultDispatcher { contract_address: share.contract_address };
    assert(vault.claimable_of(OWNER()) > 0, 'Gas: nothing to claim');
    let before = get_available_gas();
    vault.claim();
    let after = get_available_gas();
    report("w2_vault_claim", before - after, CEILING_VAULT_CLAIM);
}

// Cobbles v1, part 1 (P-61): the claims, the free spawn and a free game's game over. Each figure is
// one external call, read right before and right after it, on `Setup` with the fresh definitions
// and cobbles of `scripts/deploy.sh` (13 quests, 10 of them daily; 15 achievements with cobbles).

/// y. k's full report in a week: the largest paid report, writing the day's, the week's and the
/// account's slots of the ledger (k runs at time 0, before week 0).
#[test]
fn test_gas_y_closing_move_full_report_in_a_week() {
    start_cheat_block_timestamp_global(WEEK_1);
    let s = scored_game();
    let mut game = s.store.game(s.game_id);
    game.score = 4500;
    game.counts = GameImpl::counts_of(20, 5, 3, 4);
    s.store.set_game(game);
    let gas = surrender(@s);
    assert(s.store.game(s.game_id).score == 4500, 'Gas: score');
    report("y_closing_move_full_report_in_a_week", gas, CEILING_FULL_REPORT_IN_A_WEEK);
}

/// Wednesday 1970-01-14 (day 13, week 1), 100 s in.
const COBBLES_TIME: u64 = 13 * 86400 + 100;
const COBBLES_DAY: u64 = 13;
const COBBLES_WEEK: u64 = 1;

/// The fresh quests (`id task total start duration interval cobbles`) and achievements (`id task
/// total points`; cobbles = points, none for 9).
fn define_fresh_cobbles(systems: @Systems) {
    let setup = *systems.missions.contract_address;
    let cobbles = IMissionsCobblesDispatcher { contract_address: setup };
    start_cheat_caller_address(setup, OWNER());
    let quests: Array<(u32, u32, u32, u64, u32, u32, u8)> = array![
        (1, 1, 1, 0, 86400, 86400, 5), (5, 2, 4, 0, 86400, 259200, 5),
        (6, 2, 8, 86400, 86400, 259200, 10), (7, 2, 12, 172800, 86400, 259200, 15),
        (8, 4, 2, 0, 86400, 259200, 5), (9, 4, 3, 86400, 86400, 259200, 10),
        (10, 4, 4, 172800, 86400, 259200, 15), (11, 3, 2000, 0, 86400, 259200, 5),
        (12, 3, 5000, 86400, 86400, 259200, 10), (13, 3, 8000, 172800, 86400, 259200, 15),
        (14, 4, 5, 345600, 604800, 604800, 15), (15, 2, 30, 345600, 604800, 604800, 15),
        (16, 3, 20000, 345600, 604800, 604800, 15),
    ];
    for (id, task, total, start, duration, interval, amount) in quests {
        systems
            .missions
            .define_quest(
                id,
                QuestSchedule { start, end: 0, duration, interval },
                array![QuestTask { task_id: task, total }].span(),
                array![].span(),
            );
        cobbles.set_quest_cobbles(id, amount);
    }
    let achievements: Array<(u32, u32, u32, u16)> = array![
        (1, 10, 1, 10), (2, 1, 1, 10), (3, 1, 10, 20), (4, 1, 50, 40), (5, 6, 1, 20),
        (6, 4, 10, 20), (7, 5, 1, 30), (8, 7, 1, 30), (9, 8, 1, 50), (10, 4, 50, 40),
        (11, 5, 10, 50), (12, 6, 10, 40), (13, 7, 10, 50), (14, 7, 25, 80), (15, 1, 250, 60),
        (16, 1, 1000, 80),
    ];
    for (id, task, total, points) in achievements {
        systems
            .missions
            .define_achievement(
                id,
                AchievementWindow { start: 0, end: 0 },
                array![AchievementTask { task_id: task, total }].span(),
                points,
            );
        if id != 9 {
            cobbles.set_achievement_cobbles(id, points.try_into().unwrap());
        }
    }
    stop_cheat_caller_address(setup);
}

/// `PLAYER`'s paid game on `COBBLES_TIME`, the fresh cobbles set, and the game ended on its last
/// discard with every daily and weekly target met (30 structures, 5 forests, 20,000 points).
fn cobbles_scenario() -> (Systems, TestStore, IMissionsCobblesDispatcher) {
    start_cheat_block_timestamp_global(COBBLES_TIME);
    let (store, systems, context) = setup::spawn_game(Mode::Challenge);
    define_fresh_cobbles(@systems);
    let mut game = store.game(context.game_id);
    game.score = 20050;
    game.counts = GameImpl::counts_of(30, 5, 0, 0);
    game.tile_limit = game.tile_count.try_into().unwrap();
    store.set_game(game);
    systems.challenge.discard(context.game_id);
    let cobbles = IMissionsCobblesDispatcher {
        contract_address: systems.missions.contract_address,
    };
    start_cheat_caller_address(systems.missions.contract_address, PLAYER());
    (systems, store, cobbles)
}

/// z1. `claim_quest` of a daily quest (Public Works, day 13): the quest's slot, the day's slot and
/// the account read, two writes, one event.
#[test]
fn test_gas_z1_claim_quest() {
    let (_, _, cobbles) = cobbles_scenario();
    let before = get_available_gas();
    cobbles.claim_quest(6, COBBLES_DAY);
    let after = get_available_gas();
    report("z1_claim_quest", before - after, CEILING_CLAIM_QUEST);
}

/// z2. `claim_achievement` (Settler I): the achievement's slot and the account, one write.
#[test]
fn test_gas_z2_claim_achievement() {
    let (_, _, cobbles) = cobbles_scenario();
    let before = get_available_gas();
    cobbles.claim_achievement(2);
    let after = get_available_gas();
    report("z2_claim_achievement", before - after, CEILING_CLAIM_ACHIEVEMENT);
}

/// z3. `claim_daily_credit` on day 13: the daily list, its 10 quests, the day and the account.
#[test]
fn test_gas_z3_claim_daily_credit() {
    let (_, _, cobbles) = cobbles_scenario();
    let before = get_available_gas();
    cobbles.claim_daily_credit(COBBLES_DAY);
    let after = get_available_gas();
    report("z3_claim_daily_credit", before - after, CEILING_CLAIM_DAILY_CREDIT);
}

/// z4. `claim_weekly_credit` of week 1: the weekly list, its 3 quests, the week and the account.
#[test]
fn test_gas_z4_claim_weekly_credit() {
    let (_, _, cobbles) = cobbles_scenario();
    let before = get_available_gas();
    cobbles.claim_weekly_credit(COBBLES_WEEK);
    let after = get_available_gas();
    report("z4_claim_weekly_credit", before - after, CEILING_CLAIM_WEEKLY_CREDIT);
}

/// z5. `spawn_free`: the wiring, the game, `Setup.spend_credit`, the mint; against m, the paid
/// spawn.
#[test]
fn test_gas_z5_spawn_free() {
    let (systems, _, cobbles) = cobbles_scenario();
    cobbles.claim_daily_credit(COBBLES_DAY);
    stop_cheat_caller_address(systems.missions.contract_address);
    // [Info] A transaction of its own (`setup::next_tx`), outside the measure
    next_tx();
    let before = get_available_gas();
    systems.challenge.dispatcher().spawn_free();
    let after = get_available_gas();
    report("z5_spawn_free", before - after, CEILING_SPAWN_FREE);
}

/// z6. A free game's game over (a surrender of a fresh free game): the report of its achievement
/// entries only, no `Economy.record`; against g.
#[test]
fn test_gas_z6_free_game_over() {
    let (systems, _, cobbles) = cobbles_scenario();
    cobbles.claim_daily_credit(COBBLES_DAY);
    stop_cheat_caller_address(systems.missions.contract_address);
    let game_id = systems.challenge.spawn_free();
    // [Info] A transaction of its own (`setup::next_tx`), outside the measure
    next_tx();
    let before = get_available_gas();
    systems.challenge.dispatcher().surrender(game_id);
    let after = get_available_gas();
    report("z6_free_game_over", before - after, CEILING_FREE_GAME_OVER);
}

/// `PLAYER`'s paid game spawned (the day's prior and the guard written, as for m), `Economy`'s
/// seller `Setup`, the fresh deployment's four packs, and 70 USDC approved for `Setup` by `PLAYER`,
/// the caller of `Setup`.
fn packs_scenario() -> (Systems, IAccountPacksDispatcher) {
    let (_, systems, context) = setup::spawn_game(Mode::Challenge);
    let setup_address = systems.account.contract_address;
    start_cheat_caller_address(systems.economy.contract_address, OWNER());
    systems.economy.set_seller(setup_address);
    stop_cheat_caller_address(systems.economy.contract_address);
    let packs = IAccountPacksDispatcher { contract_address: setup_address };
    start_cheat_caller_address(setup_address, OWNER());
    packs.set_pack(1, 50, 5_000_000, true);
    packs.set_pack(2, 100, 9_000_000, true);
    packs.set_pack(3, 500, 40_000_000, true);
    packs.set_pack(4, 1000, 70_000_000, true);
    let usdc = context.token.contract_address;
    start_cheat_caller_address(usdc, PLAYER());
    IERC20Dispatcher { contract_address: usdc }.approve(setup_address, 70_000_000);
    stop_cheat_caller_address(usdc);
    start_cheat_caller_address(setup_address, PLAYER());
    (systems, packs)
}

/// z7. `buy_pack` of the 1,000-cobble pack with no referrer: the pack and the wiring read, the
/// account read and written, `Economy.addresses()`, the USDC `transferFrom` to `Economy`, then
/// `Economy.sell` (the shared money path: swap, Vault, burn, guard; `Sold`), `PackBought`.
#[test]
fn test_gas_z7_buy_pack() {
    let (_, packs) = packs_scenario();
    let before = get_available_gas();
    packs.buy_pack(4, Zero::zero(), 0);
    let after = get_available_gas();
    report("z7_buy_pack", before - after, CEILING_BUY_PACK);
}

/// z8. z7 with a referrer that counts: the referrer checks and the referral's USDC transfer.
#[test]
fn test_gas_z8_buy_pack_referred() {
    let (_, packs) = packs_scenario();
    let before = get_available_gas();
    packs.buy_pack(4, ANYONE(), 0);
    let after = get_available_gas();
    report("z8_buy_pack_referred", before - after, CEILING_BUY_PACK_REFERRED);
}

/// z9. `set_pack` by the owner, a new pack: one write, one event.
#[test]
fn test_gas_z9_set_pack() {
    let (systems, packs) = packs_scenario();
    start_cheat_caller_address(systems.account.contract_address, OWNER());
    let before = get_available_gas();
    packs.set_pack(5, 2000, 130_000_000, true);
    let after = get_available_gas();
    report("z9_set_pack", before - after, CEILING_SET_PACK);
}

/// z10. z7 as the first sale of a block (part 2's note p4): the block's time moves on by one second
/// after the spawn, so `Economy` writes the guard's rate, which z7 (the spawn's own block) does
/// not.
#[test]
fn test_gas_z10_buy_pack_first_sale_of_a_block() {
    let (_, packs) = packs_scenario();
    start_cheat_block_timestamp_global(starknet::get_block_timestamp() + 1);
    let before = get_available_gas();
    packs.buy_pack(4, Zero::zero(), 0);
    let after = get_available_gas();
    report("z10_buy_pack_first_of_block", before - after, CEILING_BUY_PACK_FIRST_OF_BLOCK);
}

/// `PLAYER` holds the 1,000 cobbles of pack 4, theme 1 is priced 50 for the 19 plans, and `Setup`
/// is called by `PLAYER`.
fn skins_scenario() -> (Systems, IAvatarSkinsDispatcher) {
    let (systems, packs) = packs_scenario();
    packs.buy_pack(4, Zero::zero(), 0);
    // [Setup] `Avatar`, the skins' shop since #1182, an allowlisted spender of `Account`
    let account = systems.account.contract_address;
    let (avatar, _) = declare("Avatar")
        .unwrap()
        .contract_class()
        .deploy(@array![OWNER().into(), account.into()])
        .unwrap();
    start_cheat_caller_address(account, OWNER());
    IAccountDispatcher { contract_address: account }.set_spender(avatar, true);
    stop_cheat_caller_address(account);
    let skins = IAvatarSkinsDispatcher { contract_address: avatar };
    start_cheat_caller_address(avatar, OWNER());
    for plan in 1..20_u8 {
        skins.set_skin_price(1, plan, 50);
    }
    start_cheat_caller_address(avatar, PLAYER());
    (systems, skins)
}

/// z11. `buy_skin`: the price, the owned word and the account read, two writes, one event.
#[test]
fn test_gas_z11_buy_skin() {
    let (_, skins) = skins_scenario();
    let before = get_available_gas();
    skins.buy_skin(1, 7);
    let after = get_available_gas();
    report("z11_buy_skin", before - after, CEILING_BUY_SKIN);
}

/// z12. `set_skins` with 1 change: the owned word of the theme and the active word read, the
/// active word written, one event.
#[test]
fn test_gas_z12_set_skins_1() {
    let (_, skins) = skins_scenario();
    skins.buy_skin(1, 7);
    let before = get_available_gas();
    skins.set_skins(array![(7, 1)].span());
    let after = get_available_gas();
    report("z12_set_skins_1", before - after, CEILING_SET_SKINS_1);
}

/// z13. `set_skins` with 19 changes of one theme (the 19 plans owned): still one read of the
/// theme's owned word and one write of the active word.
#[test]
fn test_gas_z13_set_skins_19() {
    let (_, skins) = skins_scenario();
    let mut changes: Array<(u8, u8)> = array![];
    for plan in 1..20_u8 {
        skins.buy_skin(1, plan);
        changes.append((plan, 1));
    }
    let before = get_available_gas();
    skins.set_skins(changes.span());
    let after = get_available_gas();
    report("z13_set_skins_19", before - after, CEILING_SET_SKINS_19);
}

/// z14. `set_skin_price` by the owner, a new price: one write, one event.
#[test]
fn test_gas_z14_set_skin_price() {
    let (_, skins) = skins_scenario();
    start_cheat_caller_address(skins.contract_address, OWNER());
    let before = get_available_gas();
    skins.set_skin_price(2, 7, 75);
    let after = get_available_gas();
    report("z14_set_skin_price", before - after, CEILING_SET_SKIN_PRICE);
}

/// z15. One draw through `DrawableComponent` (the test harness over the devnet mock), the game's
/// second draw (its count already written), in a transaction of its own.
#[test]
fn test_gas_z15_vrf_draw() {
    let (provider, _) = declare("MockVrfProvider")
        .unwrap()
        .contract_class()
        .deploy(@array![])
        .unwrap();
    let (harness, _) = declare("DrawHarness")
        .unwrap()
        .contract_class()
        .deploy(@array![OWNER().into(), provider.into()])
        .unwrap();
    let harness = IDrawHarnessDispatcher { contract_address: harness };
    start_cheat_transaction_hash_global('TX1');
    harness.draw(7);
    start_cheat_transaction_hash_global('TX2');
    let before = get_available_gas();
    harness.draw(7);
    let after = get_available_gas();
    report("z15_vrf_draw", before - after, CEILING_VRF_DRAW);
}

// The matchmaker (#639)

/// Credits `PLAYER` `cobbles` on `account`, as its reporter `missions`.
fn give_cobbles(missions: ContractAddress, account: ContractAddress, cobbles: u32) {
    start_cheat_caller_address(account, missions);
    IPurseDispatcher { contract_address: account }.credit(PLAYER().into(), cobbles);
    stop_cheat_caller_address(account);
}

/// `Missions` and its `Account` (`ledger`), wired as deployed: `Missions` credits the purse.
fn ledger() -> (ContractAddress, ContractAddress) {
    let (account, _) = declare("Account")
        .unwrap()
        .contract_class()
        .deploy(@array![OWNER().into()])
        .unwrap();
    let (missions, _) = declare("Missions")
        .unwrap()
        .contract_class()
        .deploy(@array![OWNER().into()])
        .unwrap();
    start_cheat_caller_address(missions, OWNER());
    IMissionsDispatcher { contract_address: missions }.set_purse(account);
    stop_cheat_caller_address(missions);
    start_cheat_caller_address(account, OWNER());
    IAccountDispatcher { contract_address: account }.set_reporter(missions, true);
    stop_cheat_caller_address(account);
    (missions, account)
}

/// `Missions` and `Account` (`Setup` until #1182), the VRF mock and `Matchmaker` at `START_MM`:
/// `OWNER` its operator, `Matchmaker` a spender of `Account` and a reporter of `Missions` (#644),
/// `PLAYER` 30 cobbles; NPC 1 at 0 crowns, NPC 2 at 150.
fn matchmaker() -> IMatchmakerDispatcher {
    start_cheat_block_timestamp_global(START_MM);
    let (setup, account) = ledger();
    let (provider, _) = declare("MockVrfProvider")
        .unwrap()
        .contract_class()
        .deploy(@array![])
        .unwrap();
    let (matchmaker, _) = declare("Matchmaker")
        .unwrap()
        .contract_class()
        .deploy(@array![OWNER().into(), setup.into(), account.into(), provider.into()])
        .unwrap();
    start_cheat_caller_address(setup, OWNER());
    IMissionsDispatcher { contract_address: setup }.set_reporter(OWNER(), true);
    IMissionsDispatcher { contract_address: setup }.set_reporter(matchmaker, true);
    stop_cheat_caller_address(setup);
    give_cobbles(setup, account, 30);
    start_cheat_caller_address(account, OWNER());
    IAccountDispatcher { contract_address: account }.set_spender(matchmaker, true);
    IAccountDispatcher { contract_address: account }.set_reporter(matchmaker, true);
    stop_cheat_caller_address(account);
    start_cheat_caller_address(matchmaker, OWNER());
    let admin = IMatchmakerAdminDispatcher { contract_address: matchmaker };
    admin.set_operator(OWNER(), true);
    admin.set_npc(1, 0);
    admin.set_npc(2, 150);
    stop_cheat_caller_address(matchmaker);
    IMatchmakerDispatcher { contract_address: matchmaker }
}

const START_MM: u64 = 1_800_000_000;

fn village_at(id: felt252) -> ContractAddress {
    (0x1000 + id).try_into().unwrap()
}

/// `count` villages joined at `START_MM` by the operator (each behind its initial shield).
fn join_villages(matchmaker: IMatchmakerDispatcher, count: felt252) {
    start_cheat_caller_address(matchmaker.contract_address, OWNER());
    let mut id = 0;
    while id != count {
        matchmaker.join(village_at(id));
        id += 1;
    }
    stop_cheat_caller_address(matchmaker.contract_address);
}

/// z16. A village joins, behind its initial shield (the pool already holds two NPCs).
#[test]
fn test_gas_z16_matchmaker_join() {
    let matchmaker = matchmaker();
    join_villages(matchmaker, 1);
    start_cheat_caller_address(matchmaker.contract_address, OWNER());
    let before = get_available_gas();
    matchmaker.join(PLAYER());
    let after = get_available_gas();
    report("z16_matchmaker_join", before - after, CEILING_MM_JOIN);
}

/// z17. A free search: the VRF draw, the nearest bucket and the offer, the player shielded.
#[test]
fn test_gas_z17_matchmaker_search() {
    let matchmaker = matchmaker();
    join_villages(matchmaker, 0);
    start_cheat_caller_address(matchmaker.contract_address, OWNER());
    matchmaker.join(PLAYER());
    start_cheat_caller_address(matchmaker.contract_address, PLAYER());
    start_cheat_transaction_hash_global('TX1');
    let before = get_available_gas();
    matchmaker.search();
    let after = get_available_gas();
    report("z17_matchmaker_search", before - after, CEILING_MM_SEARCH);
}

/// z18. A "Next": one cobble spent in `Setup`, then a draw again.
#[test]
fn test_gas_z18_matchmaker_next() {
    let matchmaker = matchmaker();
    start_cheat_caller_address(matchmaker.contract_address, OWNER());
    matchmaker.join(PLAYER());
    start_cheat_caller_address(matchmaker.contract_address, PLAYER());
    start_cheat_transaction_hash_global('TX1');
    matchmaker.search();
    start_cheat_transaction_hash_global('TX2');
    let before = get_available_gas();
    matchmaker.next();
    let after = get_available_gas();
    report("z18_matchmaker_next", before - after, CEILING_MM_NEXT);
}

/// z19. An attack start on a player, its worst case: two expired shields released, the
/// attacker's shield dropped, the defender shielded.
#[test]
fn test_gas_z19_matchmaker_start_attack() {
    let matchmaker = matchmaker();
    let address = matchmaker.contract_address;
    join_villages(matchmaker, 3);
    // No NPC; village 0's shield released by hand, villages 1 and 2 left expired in the queue
    start_cheat_caller_address(address, OWNER());
    let admin = IMatchmakerAdminDispatcher { contract_address: address };
    admin.remove_npc(1);
    admin.remove_npc(2);
    start_cheat_block_timestamp_global(START_MM + 3 * 86400);
    matchmaker.release_shields(1);
    matchmaker.join(PLAYER());
    start_cheat_caller_address(address, PLAYER());
    start_cheat_transaction_hash_global('TX1');
    assert(matchmaker.search() == village_at(0), 'not village 0');
    start_cheat_caller_address(address, OWNER());
    let before = get_available_gas();
    matchmaker.start_attack(PLAYER(), village_at(0), true);
    let after = get_available_gas();
    report("z19_matchmaker_start_attack", before - after, CEILING_MM_START);
}

/// z20. A player-versus-player attack settled with 3 stars, its worst case: both villages in the
/// pool (the defender's attack shield ended and released) and both change bucket. The attacker at
/// 90 crowns wins the offer of a +20 gap, 31, from the defender at 110: 121 (bucket 0 to 1) and 79
/// (bucket 1 to 0).
#[test]
fn test_gas_z20_matchmaker_settle() {
    let matchmaker = matchmaker();
    let address = matchmaker.contract_address;
    let defender = village_at(0);
    // No NPC: the attacker can only draw the defender
    start_cheat_caller_address(address, OWNER());
    let admin = IMatchmakerAdminDispatcher { contract_address: address };
    admin.remove_npc(1);
    admin.remove_npc(2);
    matchmaker.join(PLAYER());
    matchmaker.join(defender);
    matchmaker.set_crowns(PLAYER(), 90);
    matchmaker.set_crowns(defender, 110);
    // Both initial shields end and are released
    start_cheat_block_timestamp_global(START_MM + 3 * 86400);
    assert(matchmaker.release_shields(2) == 2, 'initial shields not released');
    start_cheat_caller_address(address, PLAYER());
    start_cheat_transaction_hash_global('TX1');
    assert(matchmaker.search() == defender, 'not the defender');
    start_cheat_caller_address(address, OWNER());
    matchmaker.start_attack(PLAYER(), defender, true);
    // The defender's attack shield ends and is released: it is back in bucket 1
    start_cheat_block_timestamp_global(START_MM + 3 * 86400 + 8 * 3600);
    assert(matchmaker.release_shields(1) == 1, 'attack shield not released');
    let before = get_available_gas();
    let outcome = matchmaker.settle(PLAYER(), 3);
    let after = get_available_gas();
    assert(outcome.gained == 31, 'not 31 crowns');
    let buckets = IBucketableDispatcher { contract_address: address };
    assert(buckets.place(PLAYER()).bucket == 1, 'attacker not in bucket 1');
    assert(buckets.place(defender).bucket == 0, 'defender not in bucket 0');
    report("z20_matchmaker_settle", before - after, CEILING_MM_SETTLE);
}

/// z21. `release_shields(2)` with two expired initial shields.
#[test]
fn test_gas_z21_matchmaker_release_shields() {
    let matchmaker = matchmaker();
    join_villages(matchmaker, 2);
    start_cheat_block_timestamp_global(START_MM + 3 * 86400);
    let before = get_available_gas();
    matchmaker.release_shields(2);
    let after = get_available_gas();
    report("z21_matchmaker_release_shields", before - after, CEILING_MM_RELEASE);
}

/// An attack's spoils of `xp` XP, packed.
fn attack_spoils(xp: u32) -> felt252 {
    Spoils { xp, source: XP_ATTACK, ..Default::default() }.pack()
}

/// `systems`' `Challenge` allowed to grant on `Account` (as a game's end will be), and the caller
/// of the next calls to `Account`.
fn grant_as_a_game(systems: @Systems) -> ISpoilsDispatcher {
    let account = *systems.account.contract_address;
    start_cheat_caller_address(account, OWNER());
    (*systems.account).set_reporter(*systems.challenge.contract_address, true);
    start_cheat_caller_address(account, *systems.challenge.contract_address);
    ISpoilsDispatcher { contract_address: account }
}

/// z22. `ISpoils::grant` of a three-star attack's XP (#1185), to an account that has played, with
/// no level gained: the purse's slot read and written, one `XpGained`.
#[test]
fn test_gas_z22_grant() {
    let (systems, _, _) = cobbles_scenario();
    let spoils = grant_as_a_game(@systems);
    let before = get_available_gas();
    spoils.grant(PLAYER().into(), attack_spoils(20));
    let after = get_available_gas();
    let level = IAccountLevelDispatcher { contract_address: systems.account.contract_address };
    assert(level.player_level(PLAYER().into()).level == 1, 'Gas: no level gained');
    report("z22_grant", before - after, CEILING_GRANT);
}

/// z22b. The same grant, which takes the player from 90 XP to level 2.
#[test]
fn test_gas_z22b_grant_level_up() {
    let (systems, _, _) = cobbles_scenario();
    let spoils = grant_as_a_game(@systems);
    spoils.grant(PLAYER().into(), attack_spoils(90));
    let before = get_available_gas();
    spoils.grant(PLAYER().into(), attack_spoils(20));
    let after = get_available_gas();
    let level = IAccountLevelDispatcher { contract_address: systems.account.contract_address };
    assert(level.player_level(PLAYER().into()).level == 2, 'Gas: a level gained');
    report("z22b_grant_level_up", before - after, CEILING_GRANT_LEVEL_UP);
}

/// z23. The `player_level` view (#641): the purse's slot read, the level and its two floors.
#[test]
fn test_gas_z23_player_level() {
    let (systems, _, _) = cobbles_scenario();
    grant_as_a_game(@systems).grant(PLAYER().into(), attack_spoils(20));
    stop_cheat_caller_address(systems.account.contract_address);
    let level = IAccountLevelDispatcher { contract_address: systems.account.contract_address };
    let before = get_available_gas();
    let progress = level.player_level(PLAYER().into());
    let after = get_available_gas();
    assert(progress.xp != 0, 'Gas: the player has XP');
    report("z23_player_level", before - after, CEILING_PLAYER_LEVEL);
}

/// z24. a0's move with nothing left to queue (#645): the tile limit is cut so that the tile
/// `held + 3` is beyond it; the next tile comes into the hand and nothing is drawn. Against a0, the
/// cost of a move's VRF draw.
#[test]
fn test_gas_z24_move_without_draw() {
    let s = ScenarioTrait::new();
    let mut game = s.store.game(s.game_id);
    game.tile_limit = (game.tile_count + 2).try_into().unwrap();
    s.store.set_game(game);
    let gas = s.build(Plan::RFFFRFFFR, Orientation::North, CENTER + 1, CENTER);
    assert(s.store.game(s.game_id).after_plan() == 0, 'Gas: drew');
    report("z24_move_without_draw", gas, CEILING_MOVE_WITHOUT_DRAW);
}

/// z25. a0's move on a game spawned before #645 (no queue, no VRF mark): one draw fills the hand
/// and both queue slots (three tiles from one random).
#[test]
fn test_gas_z25_move_fills_the_queue() {
    let s = ScenarioTrait::new();
    let mut game = s.store.game(s.game_id);
    game.queue = 0;
    s.store.set_game(game);
    let gas = s.build(Plan::RFFFRFFFR, Orientation::North, CENTER + 1, CENTER);
    assert(s.store.game(s.game_id).is_vrf(), 'Gas: no queue');
    report("z25_move_fills_the_queue", gas, CEILING_MOVE_FILLS_THE_QUEUE);
}

/// z26. `Challenge.set_vrf_provider`, by the owner.
#[test]
fn test_gas_z26_set_vrf_provider() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let challenge = systems.challenge.contract_address;
    let draw = IChallengeDrawDispatcher { contract_address: challenge };
    start_cheat_caller_address(challenge, OWNER());
    let before = get_available_gas();
    draw.set_vrf_provider('PROVIDER'.try_into().unwrap());
    let after = get_available_gas();
    report("z26_set_vrf_provider", before - after, CEILING_SET_VRF_PROVIDER);
}

/// `Account` (`Setup` until #1182) and `Avatar` (an allowlisted spender), ten parts in use, bounds
/// 20 to 100, in every part items 0 to 3 free (the owner's base set) and item 4 at 50; `PLAYER`
/// holds 500 cobbles, and owns item 4 of every part when `owned`.
fn avatar_scenario(owned: bool) -> IAvatarDispatcher {
    let setup_class = declare("Account").unwrap().contract_class();
    let (setup, _) = setup_class.deploy(@array![OWNER().into()]).unwrap();
    let avatar_class = declare("Avatar").unwrap().contract_class();
    let (address, _) = avatar_class.deploy(@array![OWNER().into(), setup.into()]).unwrap();
    start_cheat_caller_address(setup, OWNER());
    IAccountDispatcher { contract_address: setup }.set_spender(address, true);
    stop_cheat_caller_address(setup);
    let avatar = IAvatarDispatcher { contract_address: address };
    start_cheat_caller_address(address, OWNER());
    avatar.set_parts(10);
    avatar.set_price_bounds(20, 100);
    for part in 0..10_u8 {
        for id in 0..5_u8 {
            avatar.set_item(part, id, if id == 4 {
                50
            } else {
                0
            }, 0, 0);
        }
    }
    stop_cheat_caller_address(address);
    // `PLAYER`'s whole account on `Account`: 500 cobbles (its low 64 bits)
    store_felts(
        setup,
        map_entry_address(selector!("accounts"), array![PLAYER().into()].span()),
        array![500].span(),
    );
    start_cheat_caller_address(address, PLAYER());
    if owned {
        for part in 0..10_u8 {
            avatar.buy_avatar_item(part, 4, 50);
        }
    }
    avatar
}

/// The look of item `id` in each of the ten parts.
fn ten_parts(id: u8) -> u128 {
    look_of(array![id, id, id, id, id, id, id, id, id, id].span())
}

/// z27. `set_item` by the owner: a seasonal paid item (a supply and an end), the item's slot and
/// the part's end read and written, one event.
#[test]
fn test_gas_z27_avatar_set_item() {
    let avatar = avatar_scenario(false);
    start_cheat_caller_address(avatar.contract_address, OWNER());
    let before = get_available_gas();
    avatar.set_item(9, 16, 80, 0, 5000);
    let after = get_available_gas();
    report("z27_avatar_set_item", before - after, CEILING_AVATAR_SET_ITEM);
}

/// z28. `buy_avatar_item`: the item and the ownership read and written, `Setup.spend_cobbles` (the
/// account read and written, `CobblesSpent`), `AvatarItemBought`.
#[test]
fn test_gas_z28_avatar_buy() {
    let avatar = avatar_scenario(false);
    let before = get_available_gas();
    avatar.buy_avatar_item(3, 4, 50);
    let after = get_available_gas();
    report("z28_avatar_buy", before - after, CEILING_AVATAR_BUY);
}

/// z29. `set_avatar` with ten free parts: the parts in use, ten item reads, one write, one event.
#[test]
fn test_gas_z29_avatar_set_free() {
    let avatar = avatar_scenario(false);
    let before = get_available_gas();
    avatar.set_avatar(ten_parts(3));
    let after = get_available_gas();
    report("z29_avatar_set_free", before - after, CEILING_AVATAR_SET_FREE);
}

/// z30. `set_avatar` with ten owned parts, its worst case: ten item reads and ten ownership reads.
#[test]
fn test_gas_z30_avatar_set_owned() {
    let avatar = avatar_scenario(true);
    let before = get_available_gas();
    avatar.set_avatar(ten_parts(4));
    let after = get_available_gas();
    report("z30_avatar_set_owned", before - after, CEILING_AVATAR_SET_OWNED);
}

/// z31. The `items` view of a part of 17 items (the backgrounds of AVATAR-LOOK), the creator's
/// read.
#[test]
fn test_gas_z31_avatar_items() {
    let avatar = avatar_scenario(false);
    start_cheat_caller_address(avatar.contract_address, OWNER());
    avatar.set_item(9, 16, 0, 0, 0);
    let before = get_available_gas();
    let items = avatar.items(9);
    let after = get_available_gas();
    assert(items.len() == 17, 'Gas: 17 items');
    report("z31_avatar_items", before - after, CEILING_AVATAR_ITEMS);
}

/// The scenario's `Avatar` with the rename price at 50 (as `scripts/deploy.sh` sets it); the caller
/// `PLAYER`, with 500 cobbles.
fn rename_scenario() -> IAvatarNameDispatcher {
    let avatar = avatar_scenario(false);
    let names = IAvatarNameDispatcher { contract_address: avatar.contract_address };
    start_cheat_caller_address(avatar.contract_address, OWNER());
    names.set_rename_price(50);
    start_cheat_caller_address(avatar.contract_address, PLAYER());
    names
}

/// z44. A first `rename`, free: the name's key, the holder and the name read, two writes and the
/// count, one event; no cobbles.
#[test]
fn test_gas_z44_avatar_rename_free() {
    let names = rename_scenario();
    let before = get_available_gas();
    names.rename("MossyMason27", 0);
    let after = get_available_gas();
    report("z44_avatar_rename_free", before - after, CEILING_AVATAR_RENAME_FREE);
}

/// z45. A later `rename` of 15 characters with spaces, paid: the name left freed, the new one held,
/// the count, and `Setup.spend_cobbles` (its account read and written, its event).
#[test]
fn test_gas_z45_avatar_rename_paid() {
    let names = rename_scenario();
    names.rename("MossyMason27", 0);
    let before = get_available_gas();
    names.rename("Swift Carter 04", 50);
    let after = get_available_gas();
    report("z45_avatar_rename_paid", before - after, CEILING_AVATAR_RENAME_PAID);
}

// Leagues and seasons (#644)

/// Season 1 (spring) from the March equinox of 2027 and season 2 (summer) from its June solstice
/// (`paved::matchmaker::leagues::SEASON_STARTS`).
const SPRING_2027: u64 = 1805574281;
const SUMMER_2027: u64 = 1813587050;

/// The matchmaker with its season clock from the March equinox of 2027 (`START_MM` is 15 January),
/// two villages
/// (`PLAYER` and village 0) in the pool at `crowns` each in season 1 with `attacks` settled, the
/// NPCs removed;
/// the time is still in season 1.
fn matchmaker_in_season(crowns: u32, attacks: u16) -> IMatchmakerDispatcher {
    let matchmaker = matchmaker();
    let address = matchmaker.contract_address;
    let defender = village_at(0);
    start_cheat_caller_address(address, OWNER());
    let admin = IMatchmakerAdminDispatcher { contract_address: address };
    admin.set_season_clock(SPRING_2027);
    admin.remove_npc(1);
    admin.remove_npc(2);
    matchmaker.join(PLAYER());
    matchmaker.join(defender);
    start_cheat_block_timestamp_global(SPRING_2027);
    assert(matchmaker.release_shields(2) == 2, 'initial shields not released');
    matchmaker.set_crowns(PLAYER(), crowns);
    matchmaker.set_crowns(defender, crowns);
    for village in array![PLAYER(), defender] {
        store_felts(
            address,
            map_entry_address(selector!("league_records"), array![village.into()].span()),
            array![LeagueRecordPacking::pack(LeagueRecord { season: 1, peak: 22, attacks })].span(),
        );
    }
    stop_cheat_caller_address(address);
    matchmaker
}

/// z32. A 3-star settlement in season 2 of an attack started in season 1, its worst case: both
/// villages roll (each season closed with its reward credited in `Setup`, both reset from 6,000 to
/// 5,000 in Legend's bucket), then the crowns move and the PvP missions are reported.
#[test]
fn test_gas_z32_matchmaker_settle_season_end() {
    let matchmaker = matchmaker_in_season(6000, 5);
    let address = matchmaker.contract_address;
    start_cheat_caller_address(address, PLAYER());
    start_cheat_transaction_hash_global('TX1');
    assert(matchmaker.search() == village_at(0), 'not the defender');
    start_cheat_caller_address(address, OWNER());
    matchmaker.start_attack(PLAYER(), village_at(0), true);
    start_cheat_block_timestamp_global(SUMMER_2027);
    let before = get_available_gas();
    let outcome = matchmaker.settle(PLAYER(), 3);
    let after = get_available_gas();
    assert(outcome.attacker + outcome.defender == 10000, 'not reset to 5,000 each');
    report("z32_matchmaker_settle_season_end", before - after, CEILING_MM_SETTLE_SEASON_END);
}

/// z33. `close_season` of a village that ended its season in Legend: its reward credited in
/// `Setup`, its crowns reset from 6,000 to 5,000 (its bucket stays Legend's).
#[test]
fn test_gas_z33_matchmaker_close_season() {
    let matchmaker = matchmaker_in_season(6000, 5);
    start_cheat_block_timestamp_global(SUMMER_2027);
    let before = get_available_gas();
    matchmaker.close_season(PLAYER());
    let after = get_available_gas();
    report("z33_matchmaker_close_season", before - after, CEILING_MM_CLOSE_SEASON);
}

/// z34. `set_season_clock` by the owner, the clock's first write and its event.
#[test]
fn test_gas_z34_matchmaker_set_season_clock() {
    let matchmaker = matchmaker();
    let address = matchmaker.contract_address;
    start_cheat_caller_address(address, OWNER());
    let admin = IMatchmakerAdminDispatcher { contract_address: address };
    let before = get_available_gas();
    admin.set_season_clock(SPRING_2027);
    let after = get_available_gas();
    report("z34_matchmaker_set_season_clock", before - after, CEILING_MM_SET_SEASON_CLOCK);
}

/// z35. The `current_season` view, the clock read, in season 1.
#[test]
fn test_gas_z35_matchmaker_current_season() {
    let matchmaker = matchmaker_in_season(6000, 5);
    let seasons = ISeasonableDispatcher { contract_address: matchmaker.contract_address };
    let before = get_available_gas();
    let season = seasons.current_season();
    let after = get_available_gas();
    assert(season == 1, 'not season 1');
    report("z35_matchmaker_current_season", before - after, CEILING_MM_CURRENT_SEASON);
}

/// z36. The `season_clock` view.
#[test]
fn test_gas_z36_matchmaker_season_clock() {
    let matchmaker = matchmaker_in_season(6000, 5);
    let seasons = ISeasonableDispatcher { contract_address: matchmaker.contract_address };
    let before = get_available_gas();
    let clock = seasons.season_clock();
    let after = get_available_gas();
    assert(clock == SPRING_2027, 'not the clock');
    report("z36_matchmaker_season_clock", before - after, CEILING_MM_SEASON_CLOCK);
}

/// z37. The `league_record` view.
#[test]
fn test_gas_z37_matchmaker_league_record() {
    let matchmaker = matchmaker_in_season(6000, 5);
    let leagues = ILeagueableDispatcher { contract_address: matchmaker.contract_address };
    let before = get_available_gas();
    let record = leagues.league_record(PLAYER());
    let after = get_available_gas();
    assert(record.attacks == 5, 'not the record');
    report("z37_matchmaker_league_record", before - after, CEILING_MM_LEAGUE_RECORD);
}

/// z38. The `league` view, its worst case: a village of a past season, its roll computed (the
/// reward pending, the reset) with no write.
#[test]
fn test_gas_z38_matchmaker_league() {
    let matchmaker = matchmaker_in_season(6000, 5);
    start_cheat_block_timestamp_global(SUMMER_2027);
    let before = get_available_gas();
    let status = matchmaker.league(PLAYER());
    let after = get_available_gas();
    assert(status.pending == 250 && status.crowns == 5000, 'not the lazy roll');
    report("z38_matchmaker_league", before - after, CEILING_MM_LEAGUE);
}

/// `Missions` and its `Account` alone at `START_MM`, `OWNER` a reporter of `Missions`; `PLAYER`
/// holds 30 cobbles.
fn setup_for_leagues() -> ContractAddress {
    start_cheat_block_timestamp_global(START_MM);
    let (setup, account) = ledger();
    give_cobbles(setup, account, 30);
    start_cheat_caller_address(setup, OWNER());
    IMissionsDispatcher { contract_address: setup }.set_reporter(OWNER(), true);
    setup
}

/// z39. `credit_league` of a season's reward, by a reporter, to an account that holds cobbles: the
/// account read and written, one `CobblesClaimed`.
#[test]
fn test_gas_z39_credit_league() {
    let setup = setup_for_leagues();
    let league = IMissionsLeagueDispatcher { contract_address: setup };
    let before = get_available_gas();
    league.credit_league(PLAYER().into(), CLAIM_SEASON, 22, 1, 250);
    let after = get_available_gas();
    report("z39_credit_league", before - after, CEILING_CREDIT_LEAGUE);
}

/// z40. `report_outcome` (`Herald`, #1190; `report_pvp` before) of a 3-star attack, its worst
/// case: four quest entries, the day's and the week's PvP slots, both new.
#[test]
fn test_gas_z40_report_pvp() {
    let setup = setup_for_leagues();
    let herald = IHeraldDispatcher { contract_address: setup };
    let three = OutcomeTrait::attack(3).pack();
    let before = get_available_gas();
    herald.report_outcome(PLAYER().into(), three, 0);
    let after = get_available_gas();
    report("z40_report_pvp", before - after, CEILING_REPORT_PVP);
}

/// z41. The `pvp_progress` view of a day.
#[test]
fn test_gas_z41_pvp_progress() {
    let setup = setup_for_leagues();
    let league = IMissionsLeagueDispatcher { contract_address: setup };
    IHeraldDispatcher { contract_address: setup }
        .report_outcome(PLAYER().into(), OutcomeTrait::attack(3).pack(), 0);
    let before = get_available_gas();
    let day = league.pvp_progress(PLAYER().into(), 1, START_MM / DAY);
    let after = get_available_gas();
    assert(day.attacks == 1, 'not the day');
    report("z41_pvp_progress", before - after, CEILING_PVP_PROGRESS);
}

/// z42. `claim_quest` of a PvP mission (a daily quest on task 19): the quest's slot, the PvP day
/// read and written, the account read and written, one event.
#[test]
fn test_gas_z42_claim_pvp_quest() {
    let setup = setup_for_leagues();
    let daily = QuestSchedule { start: 0, end: 0, duration: 86400, interval: 86400 };
    IMissionsDispatcher { contract_address: setup }
        .define_quest(
            50, daily, array![QuestTask { task_id: 19, total: 1 }].span(), array![].span(),
        );
    let cobbles = IMissionsCobblesDispatcher { contract_address: setup };
    cobbles.set_quest_cobbles(50, 10);
    IHeraldDispatcher { contract_address: setup }
        .report_outcome(PLAYER().into(), OutcomeTrait::attack(3).pack(), 0);
    start_cheat_caller_address(setup, PLAYER());
    let before = get_available_gas();
    cobbles.claim_quest(50, START_MM / DAY);
    let after = get_available_gas();
    report("z42_claim_pvp_quest", before - after, CEILING_CLAIM_PVP_QUEST);
}

/// z43. The `season_start` view of season 2, a step of the table from the clock's season.
#[test]
fn test_gas_z43_matchmaker_season_start() {
    let matchmaker = matchmaker_in_season(6000, 5);
    let seasons = ISeasonableDispatcher { contract_address: matchmaker.contract_address };
    let before = get_available_gas();
    let start = seasons.season_start(2);
    let after = get_available_gas();
    assert(start == SUMMER_2027, 'not summer 2027');
    report("z43_matchmaker_season_start", before - after, CEILING_MM_SEASON_START);
}

/// The host of `SchedulableComponent`, its Expedition set at week 2_967's start to the season
/// calendar from week 2_968; `now` in week 2_967 (`switched` false, the schedule in force) or in
/// week 2_979 (true, the next one, in the same felt).
fn schedule_host(switched: bool) -> (IScheduleProbeDispatcher, u64) {
    let class = declare("ScheduleHost").unwrap().contract_class();
    let (address, _) = class.deploy(@array![OWNER().into()]).unwrap();
    let weekly = default_of(KIND_EXPEDITION);
    start_cheat_block_timestamp_global(schedule_starts_at(weekly, 2_967));
    let season = Schedule {
        origin: schedule_starts_at(weekly, 2_968),
        since: 2_968,
        window_days: 5,
        phase_day_1: 4,
        every: 13,
        phase_of_cycle: 2,
        ..weekly,
    };
    start_cheat_caller_address(address, OWNER());
    ISchedulableAdminDispatcher { contract_address: address }.set_schedule(KIND_EXPEDITION, season);
    stop_cheat_caller_address(address);
    let week = if switched {
        2_979
    } else {
        2_967
    };
    let now = schedule_starts_at(weekly, week) + 345600;
    start_cheat_block_timestamp_global(now);
    (IScheduleProbeDispatcher { contract_address: address }, now)
}

/// s0. `owner`: one storage read of a felt, nothing else; the call and a read, as a base.
#[test]
fn test_gas_s0_schedule_base() {
    let (host, _) = schedule_host(false);
    let owner = IOwnableDispatcher { contract_address: host.contract_address };
    let before = get_available_gas();
    let v = owner.owner();
    let after = get_available_gas();
    assert(v == OWNER(), 'owner');
    report("s0_schedule_base", before - after, CEILING_SCHEDULE_BASE);
}

/// s1. `period_at` before the switch (the schedule in force): one felt read, one division.
#[test]
fn test_gas_s1_schedule_period_at() {
    let (host, now) = schedule_host(false);
    let before = get_available_gas();
    let period = host.period_at(KIND_EXPEDITION, now);
    let after = get_available_gas();
    assert(period == 2_967, 'period');
    report("s1_schedule_period_at", before - after, CEILING_SCHEDULE_PERIOD_AT);
}

/// s2. `phase_at` before the switch: one felt read, one division, the offsets compared.
#[test]
fn test_gas_s2_schedule_phase_at() {
    let (host, now) = schedule_host(false);
    let before = get_available_gas();
    let phase = host.phase_at(KIND_EXPEDITION, now);
    let after = get_available_gas();
    assert(phase == 0, 'phase');
    report("s2_schedule_phase_at", before - after, CEILING_SCHEDULE_PHASE_AT);
}

/// s3. `period_at` after the switch: the same one felt read, the next schedule's half decoded.
#[test]
fn test_gas_s3_schedule_period_at_switched() {
    let (host, now) = schedule_host(true);
    let before = get_available_gas();
    let period = host.period_at(KIND_EXPEDITION, now);
    let after = get_available_gas();
    assert(period == 2_979, 'period');
    report("s3_schedule_period_at_switched", before - after, CEILING_SCHEDULE_PERIOD_AT_SWITCHED);
}

/// s5. `phase_at` after the switch.
#[test]
fn test_gas_s5_schedule_phase_at_switched() {
    let (host, now) = schedule_host(true);
    let before = get_available_gas();
    let phase = host.phase_at(KIND_EXPEDITION, now);
    let after = get_available_gas();
    assert(phase == 1, 'phase');
    report("s5_schedule_phase_at_switched", before - after, CEILING_SCHEDULE_PHASE_AT_SWITCHED);
}

/// s6. `schedule` (view of the ABI): the felt, one read.
#[test]
fn test_gas_s6_schedule_view() {
    let (host, _) = schedule_host(true);
    let views = ISchedulableDispatcher { contract_address: host.contract_address };
    let before = get_available_gas();
    let felt = views.schedule(KIND_EXPEDITION);
    let after = get_available_gas();
    assert(felt != 0, 'felt');
    report("s6_schedule_view", before - after, CEILING_SCHEDULE_VIEW);
}

/// s7. `clock_at` (view of the ABI) after the switch: one read, period, phase, day and opening.
#[test]
fn test_gas_s7_schedule_clock_at() {
    let (host, now) = schedule_host(true);
    let views = ISchedulableDispatcher { contract_address: host.contract_address };
    let before = get_available_gas();
    let clock = views.clock_at(KIND_EXPEDITION, now);
    let after = get_available_gas();
    assert(clock == (2_979, 1, 4, true), 'clock');
    report("s7_schedule_clock_at", before - after, CEILING_SCHEDULE_CLOCK_AT);
}

/// s4. `set_schedule` after the switch: the owner, the felt read, the schedule in force taken
/// from its next half, the felt written, an event.
#[test]
fn test_gas_s4_schedule_set() {
    let (host, _) = schedule_host(true);
    let weekly = default_of(KIND_EXPEDITION);
    let back = Schedule { origin: schedule_starts_at(weekly, 2_991), since: 2_991, ..weekly };
    let admin = ISchedulableAdminDispatcher { contract_address: host.contract_address };
    start_cheat_caller_address(host.contract_address, OWNER());
    let before = get_available_gas();
    admin.set_schedule(KIND_EXPEDITION, back);
    let after = get_available_gas();
    report("s4_schedule_set", before - after, CEILING_SCHEDULE_SET);
}

// A2 (#1180): the engine as one class

const ENGINE_KIND: felt252 = 'ENGINE_GAS';

/// The host of the tests on `Engine`, its VRF the devnet mock, a game started by `PLAYER`.
fn engine_host() -> (IEngineHostMockDispatcher, TestStore) {
    let engine = *declare("Engine").unwrap().contract_class().class_hash;
    let class = declare("EngineHostMock").unwrap().contract_class();
    // [Info] At a fixed address, as `Challenge` (`setup::deploy_challenge`): the VRF mock's words
    // are salted with the caller, so a deployed address (a hash of the class of `Engine` among its
    // calldata) would move the draws, and the cost of each, with every change of the engine (#1193)
    let (address, _) = class
        .deploy_at(@array![OWNER().into(), engine.into()], ENGINE_HOST_ADDRESS.try_into().unwrap())
        .unwrap();
    let host = IEngineHostMockDispatcher { contract_address: address };
    let provider = declare("MockVrfProvider").unwrap().contract_class();
    let (provider, _) = provider.deploy(@array![]).unwrap();
    start_cheat_caller_address(address, OWNER());
    host.set_vrf_provider(provider);
    start_cheat_caller_address(address, PLAYER());
    (host, TestStoreTrait::new(address))
}

/// The tile in hand of the engine host's game made `plan`.
fn engine_force(store: TestStore, game_id: u32, plan: Plan) {
    let game = store.game(game_id);
    let builder = store.builder(game, PLAYER().into());
    let mut tile = store.tile(game, builder.tile_id);
    tile.plan = plan.into();
    store.set_tile(tile);
}

fn engine_game() -> (IEngineHostMockDispatcher, TestStore, u32) {
    let (host, store) = engine_host();
    next_tx();
    let game_id = host.start('RANDOM', false);
    (host, store, game_id)
}

/// e1. A game started through `Engine.start` (the host gives the spawn's word).
#[test]
fn test_gas_e1_engine_start() {
    let (host, _) = engine_host();
    next_tx();
    let before = get_available_gas();
    host.start('RANDOM', false);
    let after = get_available_gas();
    report("e1_engine_start", before - after, CEILING_ENGINE_START);
}

/// e2. Scenario a through `Engine.build`: a 2-tile city closed, the next tile drawn by the engine.
#[test]
fn test_gas_e2_engine_simple_move() {
    let (host, store, game_id) = engine_game();
    engine_force(store, game_id, Plan::FFCFFFCFF);
    next_tx();
    let before = get_available_gas();
    host.build(game_id, Orientation::North, CENTER, CENTER + 1, MoveRandom::Drawn(ENGINE_KIND));
    let after = get_available_gas();
    assert(store.game(game_id).score > 0, 'Gas: city not scored');
    report("e2_engine_simple_move", before - after, CEILING_ENGINE_SIMPLE_MOVE);
}

/// e3. A discard through `Engine.discard`, the next tile drawn by the engine.
#[test]
fn test_gas_e3_engine_discard() {
    let (host, _, game_id) = engine_game();
    next_tx();
    let before = get_available_gas();
    host.discard(game_id, MoveRandom::Drawn(ENGINE_KIND));
    let after = get_available_gas();
    report("e3_engine_discard", before - after, CEILING_ENGINE_DISCARD);
}

/// e4. A game ended by its player through `Engine.finish`.
#[test]
fn test_gas_e4_engine_finish() {
    let (host, _, game_id) = engine_game();
    next_tx();
    let before = get_available_gas();
    let tally = host.finish(game_id);
    let after = get_available_gas();
    assert(tally != 0, 'Gas: no tally');
    report("e4_engine_finish", before - after, CEILING_ENGINE_FINISH);
}

fn engine_at(d: i32) -> u32 {
    if d >= 0 {
        CENTER + d.try_into().unwrap()
    } else {
        CENTER - (-d).try_into().unwrap()
    }
}

/// e5. A whole run of 37 moves in one `Engine.replay`: Story's 38-tile level
/// (`src/tests/story.cairo`, deck_38, 5629 points), a new board, every move checked.
#[test]
fn test_gas_e5_engine_replay_38() {
    let (host, _) = engine_host();
    let plans: Array<u8> = array![
        14, 9, 8, 1, 13, 7, 10, 13, 15, 13, 18, 16, 7, 2, 13, 7, 12, 12, 10, 12, 10, 15, 10, 16, 13,
        3, 16, 4, 10, 2, 17, 5, 13, 11, 4, 9, 5,
    ];
    let line: Array<(u8, i32, i32)> = array![
        (1, 0, 1), (1, 1, 0), (3, 1, -1), (0, 0, 0), (4, 0, -1), (2, -1, 1), (2, 0, 2), (1, 1, 1),
        (3, -1, 0), (1, 2, 0), (1, 2, -1), (2, 2, 1), (1, 1, -2), (1, -2, 1), (1, 0, -2),
        (3, -1, 2), (2, -1, -1), (4, -2, -1), (2, 0, 3), (3, 1, 2), (1, -2, 0), (1, -3, 0),
        (2, 3, 0), (3, -1, -2), (2, 3, -1), (1, -3, 1), (3, 2, 2), (1, 2, -2), (1, 0, -3),
        (3, 3, -2), (1, 0, 4), (1, 1, 3), (4, 3, 1), (4, 1, -3), (1, 2, -3), (3, -3, -1),
        (1, -1, 3),
    ];
    let mut moves: Array<ReplayMove> = array![];
    let mut plans = plans.span();
    for (o, x, y) in line {
        let plan = *plans.pop_front().unwrap();
        if o == 0 {
            moves.append(ReplayMove { plan, discard: true, orientation: 0, x: 0, y: 0 });
        } else {
            moves
                .append(
                    ReplayMove {
                        plan, discard: false, orientation: o, x: engine_at(x), y: engine_at(y),
                    },
                );
        }
    }
    let board = Board {
        game_id: 0,
        player_id: PLAYER().into(),
        tile_limit: 38,
        starter: BoardTile { plan: 9, orientation: 3, x: CENTER, y: CENTER },
        placed: array![].span(),
        checked: true,
        fits: true,
        kept: false,
    };
    let before = get_available_gas();
    let out = host.replay(board, moves.span());
    let after = get_available_gas();
    assert(out.score == 5629, 'Gas: 5629');
    report("e5_engine_replay_38", before - after, CEILING_ENGINE_REPLAY_38);
}

/// e6. One tile placed on a kept board by `Engine.replay` (a village's place): the game read, the
/// move, the state written.
#[test]
fn test_gas_e6_engine_replay_one_move() {
    let (host, _) = engine_host();
    let mut board = Board {
        game_id: 0,
        player_id: PLAYER().into(),
        tile_limit: 100,
        starter: BoardTile { plan: 9, orientation: 3, x: CENTER, y: CENTER },
        placed: array![].span(),
        checked: false,
        fits: true,
        kept: true,
    };
    board.game_id = host.replay(board, array![].span()).game_id;
    let road = ReplayMove { plan: 17, discard: false, orientation: 1, x: CENTER + 1, y: CENTER };
    let before = get_available_gas();
    host.replay(board, array![road].span());
    let after = get_available_gas();
    report("e6_engine_replay_one_move", before - after, CEILING_ENGINE_REPLAY_ONE_MOVE);
}

// The inventory, the Town Hall and the layout slots (#1186, B2, `docs/architecture/village-v2.md`):
// `Account` alone, no wiring (none of these calls another contract), the purse's slot written by
// the test before the window.

/// `Account`, deployed alone, with `PLAYER`'s purse set to `purse`; the caller of its next calls
/// `PLAYER`.
fn estate_account(purse: Purse) -> ContractAddress {
    let class = declare("Account").unwrap().contract_class();
    let (account, _) = class.deploy(@array![OWNER().into()]).unwrap();
    let slot = map_entry_address(selector!("accounts"), array![PLAYER().into()].span());
    store_felts(account, slot, array![PursePacking::pack(purse)].span());
    start_cheat_caller_address(account, PLAYER());
    account
}

/// z46. `found()`: the purse's slot read and written (the Town Hall at 1), the starter's index (one
/// Poseidon), its 8 plans added to the inventory's page (one read, one write), `Founded`.
#[test]
fn test_gas_z46_found() {
    let account = estate_account(Default::default());
    let estate = IAccountEstateDispatcher { contract_address: account };
    let before = get_available_gas();
    estate.found();
    let after = get_available_gas();
    assert(
        IEstateDispatcher { contract_address: account }.estate(PLAYER().into()).level == 1,
        'Gas: founded',
    );
    report("z46_found", before - after, CEILING_FOUND);
}

/// z47. `upgrade_town_hall` from level 1 to 2: the purse's slot read once (cobbles, XP, level) and
/// written once, `CobblesSpent` and `TownHallUpgraded`.
#[test]
fn test_gas_z47_upgrade_town_hall() {
    let account = estate_account(Purse { cobbles: 100, xp: 100, estate: hall_byte(1, 0), shop: 0 });
    let estate = IAccountEstateDispatcher { contract_address: account };
    let before = get_available_gas();
    estate.upgrade_town_hall(40);
    let after = get_available_gas();
    report("z47_upgrade_town_hall", before - after, CEILING_UPGRADE_TOWN_HALL);
}

/// z48. `buy_layout_slot(1, 100)`: the purse's slot read and written once, `CobblesSpent` and
/// `LayoutSlotBought`.
#[test]
fn test_gas_z48_buy_layout_slot() {
    let account = estate_account(Purse { cobbles: 400, xp: 0, estate: hall_byte(1, 0), shop: 0 });
    let estate = IAccountEstateDispatcher { contract_address: account };
    let before = get_available_gas();
    estate.buy_layout_slot(1, 100);
    let after = get_available_gas();
    report("z48_buy_layout_slot", before - after, CEILING_BUY_LAYOUT_SLOT);
}

/// z49. `IEstate::estate`, `Village`'s one read (#1189, B5): the purse's slot and the inventory's
/// page, on a founded village.
#[test]
fn test_gas_z49_estate() {
    let account = estate_account(Default::default());
    IAccountEstateDispatcher { contract_address: account }.found();
    let view = IEstateDispatcher { contract_address: account };
    let before = get_available_gas();
    let estate = view.estate(PLAYER().into());
    let after = get_available_gas();
    assert(estate.slots == 9, 'Gas: 9 slots');
    report("z49_estate", before - after, CEILING_ESTATE);
}

/// z50. `Challenge.set_engine_class`, by the owner, to the `Engine` class it was deployed with.
#[test]
fn test_gas_z50_challenge_set_engine_class() {
    let (_, systems, _) = setup::spawn_game(Mode::None);
    let challenge = systems.challenge.contract_address;
    let class: starknet::ClassHash = setup::engine_class().try_into().unwrap();
    let host = IEngineHostDispatcher { contract_address: challenge };
    start_cheat_caller_address(challenge, OWNER());
    let before = get_available_gas();
    host.set_engine_class(class);
    let after = get_available_gas();
    assert(host.engine_class() == class, 'Gas: class not set');
    report("z50_challenge_set_engine_class", before - after, CEILING_CHALLENGE_SET_ENGINE_CLASS);
}

/// z51. `Story.set_engine_class`, by the owner, to the `Engine` class it was deployed with.
#[test]
fn test_gas_z51_story_set_engine_class() {
    let engine = setup::engine_class();
    let class = declare("Story").unwrap().contract_class();
    let (story, _) = class.deploy(@array![OWNER().into(), 'ACCOUNT', engine]).unwrap();
    let host = IEngineHostDispatcher { contract_address: story };
    start_cheat_caller_address(story, OWNER());
    let before = get_available_gas();
    host.set_engine_class(engine.try_into().unwrap());
    let after = get_available_gas();
    assert(host.engine_class() == engine.try_into().unwrap(), 'Gas: class not set');
    report("z51_story_set_engine_class", before - after, CEILING_STORY_SET_ENGINE_CLASS);
}

// Story's run end (#1192, B8): `Story` on `Engine`, wired to `Account`, one of its reporters

/// `Story` wired to a fresh `Account`, its Tutorial level 1 set (`RFRFRFRFR` twice, target 321).
/// The caller `PLAYER`.
fn story_world(target: u32) -> (IStoryDispatcher, ContractAddress) {
    let (_, account) = ledger();
    let (story, _) = declare("Story")
        .unwrap()
        .contract_class()
        .deploy(@array![OWNER().into(), account.into(), setup::engine_class()])
        .unwrap();
    start_cheat_caller_address(account, OWNER());
    IAccountDispatcher { contract_address: account }.set_reporter(story, true);
    stop_cheat_caller_address(account);
    let story = IStoryDispatcher { contract_address: story };
    start_cheat_caller_address(story.contract_address, OWNER());
    story.set_campaign(1, 12, 2);
    let starter = StoryTile { plan: 9, orientation: 3, x: CENTER, y: CENTER };
    story.set_level(1, 1, array![17, 17].span(), starter, array![].span(), target);
    start_cheat_caller_address(story.contract_address, PLAYER());
    (story, account)
}

/// The best line of Tutorial level 1: a crossroads either side of the starter's road, 321.
fn first_stone() -> Span<StoryMove> {
    array![
        StoryMove { discard: false, orientation: 1, x: CENTER + 1, y: CENTER },
        StoryMove { discard: false, orientation: 1, x: CENTER - 1, y: CENTER },
    ]
        .span()
}

/// z90. A run's first 3 stars: the replay, the progress, and one grant to `Account` (15 XP in the
/// purse's slot, `XpGained`, a basic chest queued, `ChestGranted`).
#[test]
fn test_gas_z90_story_run_chest() {
    let (story, account) = story_world(321);
    let before = get_available_gas();
    let stars = story.submit_run(1, 1, first_stone());
    let after = get_available_gas();
    assert(stars == 3, 'Gas: 3 stars');
    let chests = IAccountChestsDispatcher { contract_address: account }.chests(PLAYER().into());
    assert(chests.count == 1, 'Gas: one chest');
    report("z90_story_run_chest", before - after, CEILING_STORY_RUN_CHEST);
}

/// z91. The same run again: no star gained, no call.
#[test]
fn test_gas_z91_story_run_no_star() {
    let (story, _) = story_world(321);
    story.submit_run(1, 1, first_stone());
    let before = get_available_gas();
    story.submit_run(1, 1, first_stone());
    let after = get_available_gas();
    report("z91_story_run_no_star", before - after, CEILING_STORY_RUN_NO_STAR);
}

/// z92. A first star (target 459: 321 is under 70 %): one grant, 5 XP, no chest.
#[test]
fn test_gas_z92_story_run_xp() {
    let (story, account) = story_world(459);
    let before = get_available_gas();
    let stars = story.submit_run(1, 1, first_stone());
    let after = get_available_gas();
    assert(stars == 1, 'Gas: 1 star');
    let chests = IAccountChestsDispatcher { contract_address: account }.chests(PLAYER().into());
    assert(chests.count == 0, 'Gas: no chest');
    report("z92_story_run_xp", before - after, CEILING_STORY_RUN_XP);
}

/// z93. `Story.set_account`, by the owner: the slot written, `AccountSet`.
#[test]
fn test_gas_z93_story_set_account() {
    let (story, account) = story_world(321);
    let wiring = IStoryAccountDispatcher { contract_address: story.contract_address };
    start_cheat_caller_address(story.contract_address, OWNER());
    let before = get_available_gas();
    wiring.set_account(account);
    let after = get_available_gas();
    assert(wiring.account() == account, 'Gas: account not set');
    report("z93_story_set_account", before - after, CEILING_STORY_SET_ACCOUNT);
}

// The chests (#1187, B3, `docs/architecture/village-rewards.md`): `Account` alone with the VRF
// mock, `PLAYER`'s chests granted before the window by `REPORTER`. `Account` is deployed at a
// fixed address (`CHEST_ACCOUNT_ADDRESS`, #1197): the mock's word is salted with its caller, so at
// a deployed address, which hashes `Account`'s class, any change to `Account` moved the chests'
// draws and their cost (z53 1,659,870 -> 1,840,631 in CI when `credit_at_level` was added). At the
// fixed address, measured on `Account`'s modules built alone (2026-12-05, test profile, z52 equal
// to CI's 886,309): z53 1,659,870, z54 1,781,422, z55 2,397,113, under their ceilings.

const CHEST_ACCOUNT_ADDRESS: felt252 = 'CHEST_ACCOUNT';

fn chest_account() -> ContractAddress {
    let class = declare("Account").unwrap().contract_class();
    let (account, _) = class
        .deploy_at(@array![OWNER().into()], CHEST_ACCOUNT_ADDRESS.try_into().unwrap())
        .unwrap();
    let (provider, _) = declare("MockVrfProvider")
        .unwrap()
        .contract_class()
        .deploy(@array![])
        .unwrap();
    start_cheat_caller_address(account, OWNER());
    IAccountDispatcher { contract_address: account }
        .set_reporter('REPORTER'.try_into().unwrap(), true);
    IAccountChestsDispatcher { contract_address: account }.set_vrf_provider(provider);
    start_cheat_caller_address(account, 'REPORTER'.try_into().unwrap());
    account
}

/// An attack's spoils of 20 XP and a chest of `rank` at league 22.
fn chest_spoils(rank: u8) -> felt252 {
    Spoils { xp: 20, chest: rank, source: XP_ATTACK, league: 22, cobbles: 0 }.pack()
}

/// `PLAYER` opens its oldest chest, of `rank`, in a transaction of its own.
fn open_chest_gas(rank: u8) -> u128 {
    let account = chest_account();
    ISpoilsDispatcher { contract_address: account }.grant(PLAYER().into(), chest_spoils(rank));
    start_cheat_caller_address(account, PLAYER());
    start_cheat_transaction_hash_global('CHEST');
    let chests = IAccountChestsDispatcher { contract_address: account };
    let before = get_available_gas();
    chests.open_chest();
    let after = get_available_gas();
    assert(chests.chests(PLAYER().into()).rank == rank, 'Gas: chest open');
    before - after
}

/// z52. `ISpoils::grant` of an attack's XP with an epic chest: the purse's slot read and written
/// (`XpGained`), then the chests' slot read and written (`ChestGranted`), on an account that holds
/// one chest already.
#[test]
fn test_gas_z52_grant_chest() {
    let account = chest_account();
    let spoils = ISpoilsDispatcher { contract_address: account };
    spoils.grant(PLAYER().into(), chest_spoils(1));
    let before = get_available_gas();
    spoils.grant(PLAYER().into(), chest_spoils(3));
    let after = get_available_gas();
    let chests = IAccountChestsDispatcher { contract_address: account }.chests(PLAYER().into());
    assert(chests.count == 2, 'Gas: two chests');
    report("z52_grant_chest", before - after, CEILING_GRANT_CHEST);
}

/// z53. `open_chest` of a basic chest: the slot read, the VRF draw (the one call), one plan drawn,
/// the Cobbles' roll, the slot written, `ChestOpened`.
#[test]
fn test_gas_z53_open_basic() {
    report("z53_open_basic", open_chest_gas(1), CEILING_OPEN_BASIC);
}

/// z54. `open_chest` of a rare chest: two plans drawn.
#[test]
fn test_gas_z54_open_rare() {
    report("z54_open_rare", open_chest_gas(2), CEILING_OPEN_RARE);
}

/// z55. `open_chest` of an epic chest: three plans drawn.
#[test]
fn test_gas_z55_open_epic() {
    report("z55_open_epic", open_chest_gas(3), CEILING_OPEN_EPIC);
}

/// z56. `claim_chest` of an open epic chest's third plan: the slot read and written, the
/// inventory's page read and written, `ChestClaimed`. No call.
#[test]
fn test_gas_z56_claim_chest() {
    let account = chest_account();
    ISpoilsDispatcher { contract_address: account }.grant(PLAYER().into(), chest_spoils(3));
    start_cheat_caller_address(account, PLAYER());
    start_cheat_transaction_hash_global('CHEST');
    let chests = IAccountChestsDispatcher { contract_address: account };
    chests.open_chest();
    let before = get_available_gas();
    chests.claim_chest(2);
    let after = get_available_gas();
    assert(chests.chests(PLAYER().into()).rank == 0, 'Gas: chest claimed');
    report("z56_claim_chest", before - after, CEILING_CLAIM_CHEST);
}

/// z57. `Account.set_vrf_provider`, by the owner: the owner read, the provider written,
/// `VrfProviderSet`.
#[test]
fn test_gas_z57_account_set_vrf_provider() {
    let class = declare("Account").unwrap().contract_class();
    let (account, _) = class.deploy(@array![OWNER().into()]).unwrap();
    let provider: ContractAddress = 'PROVIDER'.try_into().unwrap();
    start_cheat_caller_address(account, OWNER());
    let chests = IAccountChestsDispatcher { contract_address: account };
    let before = get_available_gas();
    chests.set_vrf_provider(provider);
    let after = get_available_gas();
    let view = paved::components::drawable::IDrawableDispatcher { contract_address: account };
    assert(
        paved::components::drawable::IDrawableDispatcherTrait::vrf_provider(view) == provider,
        'Gas: provider set',
    );
    report("z57_account_set_vrf_provider", before - after, CEILING_ACCOUNT_SET_VRF_PROVIDER);
}

/// z58. The `chests` view of a player with two pending chests and one open: the slot read.
#[test]
fn test_gas_z58_chests_view() {
    let account = chest_account();
    let spoils = ISpoilsDispatcher { contract_address: account };
    spoils.grant(PLAYER().into(), chest_spoils(3));
    spoils.grant(PLAYER().into(), chest_spoils(1));
    spoils.grant(PLAYER().into(), chest_spoils(2));
    start_cheat_caller_address(account, PLAYER());
    start_cheat_transaction_hash_global('CHEST');
    let chests = IAccountChestsDispatcher { contract_address: account };
    chests.open_chest();
    let before = get_available_gas();
    let view = chests.chests(PLAYER().into());
    let after = get_available_gas();
    assert(view.count == 2 && view.rank == 3, 'Gas: two pending, one open');
    report("z58_chests_view", before - after, CEILING_CHESTS_VIEW);
}

/// z59. `Account.vrf_provider` (`IDrawable`): one read.
#[test]
fn test_gas_z59_account_vrf_provider() {
    let account = chest_account();
    let view = paved::components::drawable::IDrawableDispatcher { contract_address: account };
    let before = get_available_gas();
    let provider = paved::components::drawable::IDrawableDispatcherTrait::vrf_provider(view);
    let after = get_available_gas();
    assert(provider.is_non_zero(), 'Gas: a provider');
    report("z59_account_vrf_provider", before - after, CEILING_ACCOUNT_VRF_PROVIDER);
}

// The daily tile shop (#1188, B4, `docs/architecture/village-rewards.md`, section 11): `Account`
// alone, `PLAYER`'s purse holding cobbles and a Town Hall, on a day of the parity fixture.

const SHOP_TODAY: u32 = 20_406;

/// z60. `buy_tile` of the day's second offer when the first was bought: the day's offers read
/// (stored by the first), the purse's slot read once (cobbles, the day's purchases) and written
/// once, `CobblesSpent`, the inventory's page read and written, `TileBought`. No call.
#[test]
fn test_gas_z60_buy_tile() {
    let account = estate_account(Purse { cobbles: 500, xp: 100, estate: hall_byte(1, 0), shop: 0 });
    start_cheat_block_timestamp_global(SHOP_TODAY.into() * SHOP_DAY + 3_600);
    let shop = IAccountShopDispatcher { contract_address: account };
    let drawn = offers(SHOP_TODAY);
    shop.buy_tile(SHOP_TODAY, 0, shop_price(offer_at(drawn, 0)));
    let cost = shop_price(offer_at(drawn, 1));
    let before = get_available_gas();
    shop.buy_tile(SHOP_TODAY, 1, cost);
    let after = get_available_gas();
    let purse = IAccountDispatcher { contract_address: account }.purse(PLAYER().into());
    assert(purse.shop == SHOP_TODAY * 8 + 3, 'Gas: two offers bought');
    report("z60_buy_tile", before - after, CEILING_BUY_TILE);
}

/// z60b. The day's first `buy_tile`, by anyone: as z60, the offers drawn (three Poseidons) and
/// stored for the day instead of read.
#[test]
fn test_gas_z60b_buy_tile_first_of_the_day() {
    let account = estate_account(Purse { cobbles: 500, xp: 100, estate: hall_byte(1, 0), shop: 0 });
    start_cheat_block_timestamp_global(SHOP_TODAY.into() * SHOP_DAY + 3_600);
    let shop = IAccountShopDispatcher { contract_address: account };
    let cost = shop_price(offer_at(offers(SHOP_TODAY), 1));
    let before = get_available_gas();
    shop.buy_tile(SHOP_TODAY, 1, cost);
    let after = get_available_gas();
    report("z60b_buy_tile_first", before - after, CEILING_BUY_TILE_FIRST);
}

/// z61. The `shop_offers` view: the day's offers drawn, no storage.
#[test]
fn test_gas_z61_shop_offers_view() {
    let account = estate_account(Default::default());
    let shop = IAccountShopDispatcher { contract_address: account };
    let before = get_available_gas();
    let drawn = shop.shop_offers(SHOP_TODAY);
    let after = get_available_gas();
    assert(drawn == offers(SHOP_TODAY), 'Gas: the day offers');
    report("z61_shop_offers_view", before - after, CEILING_SHOP_OFFERS_VIEW);
}

/// z62. The issue's proposal 1, decided by measure: the day's offers drawn (three Poseidons and the
/// partial Fisher-Yates, `paved::shop::rules::offers`) against one storage read, the cost of the
/// offers stored once a day. Each is run 10 times in a loop (straight-line code pays its gas
/// before the measure starts; a loop pays it each turn), and the mean reported. The draw costs
/// more than the read, so the day's first purchase stores the offers (`ShopComponent`); if the
/// draw became the cheaper, this test fails and the store should go. It checks that condition
/// only: the store also costs the day's first purchase a write, weighed in
/// `village-rewards.md`, section 11 (z60 against z60b, both variants).
#[test]
fn test_gas_z62_shop_offers_draw_against_a_read() {
    let mut drawn: u32 = 0;
    let mut day = SHOP_TODAY;
    let before = get_available_gas();
    while day != SHOP_TODAY + 10 {
        drawn = drawn | offers(day);
        day += 1;
    }
    let after = get_available_gas();
    let draw = (before - after) / 10;
    let mut stored: felt252 = 0;
    let mut key: felt252 = 0;
    let before = get_available_gas();
    while key != 10 {
        let address = starknet::storage_access::storage_address_from_base(
            starknet::storage_access::storage_base_address_from_felt252(key),
        );
        stored += starknet::syscalls::storage_read_syscall(0, address).unwrap();
        key += 1;
    }
    let after = get_available_gas();
    let read = (before - after) / 10;
    assert(drawn != 0 && stored == 0, 'Gas: drawn, nothing stored');
    println!("GAS z62_storage_read: {}", read);
    println!("GAS z62_draw: {}", draw);
    assert(draw > read, 'Gas: the draw is cheaper');
    report("z62_shop_offers_draw", draw, CEILING_SHOP_OFFERS_DRAW);
}

// The village's layouts (#1189, B5, `docs/architecture/village-v2.md`): `Village` on the `Engine`
// class, `Account` alone as its estate, `PLAYER`'s purse and inventory written by the test. The
// layouts are game-core's (`contracts/fixtures/village.json`): its first layout of 26 tiles (a
// Town Hall at level 10, 27 slots) and its first 8 and 16 tiles (a prefix of the canonical order
// is a layout of its own), saved at 9, 17 and 27 slots.

#[derive(Drop, Serde)]
struct VillageFixture {
    cases: Array<u32>,
    origin: u8,
    town_hall: Array<u8>,
    version: u8,
}

/// The fixture's first valid layout of 26 tiles, and the inventory it is checked against (a page).
fn largest_layout() -> (Array<LayoutTile>, felt252) {
    let fixture = FileParser::<VillageFixture>::parse_json(@FileTrait::new("fixtures/village.json"))
        .unwrap();
    let values = fixture.cases.span();
    let mut at: u32 = 0;
    loop {
        let n = *values.at(at + 3);
        let next = at + 4 + 4 * n + 19;
        if *values.at(at) == 27 && *values.at(at + 1) == 0 && n == 26 {
            let mut tiles: Array<LayoutTile> = array![];
            let mut i: u32 = 0;
            while i != n {
                let base = at + 4 + 4 * i;
                tiles
                    .append(
                        LayoutTile {
                            plan: (*values.at(base)).try_into().unwrap(),
                            orientation: (*values.at(base + 1)).try_into().unwrap(),
                            x: (*values.at(base + 2)).try_into().unwrap(),
                            y: (*values.at(base + 3)).try_into().unwrap(),
                        },
                    );
                i += 1;
            }
            let mut page: felt252 = 0;
            let mut plan: u8 = 1;
            while plan <= 19 {
                let held: u16 = (*values.at(at + 4 + 4 * n + plan.into() - 1)).try_into().unwrap();
                page = stock_add(page, stock_copies(held, stock_locate(plan).unwrap().1));
                plan += 1;
            }
            break (tiles, page);
        }
        at = next;
    }
}

/// `Village` reading `Account`'s estate, `PLAYER` founded at Town Hall `level` with `page`; the
/// caller of `Village` is `PLAYER`.
fn layout_village(level: u8, page: felt252) -> IVillageDispatcher {
    let account = estate_account(Purse { cobbles: 0, xp: 0, estate: hall_byte(level, 0), shop: 0 });
    let stock = map_entry_address(selector!("stock"), array![PLAYER().into(), 0].span());
    store_felts(account, stock, array![page].span());
    let class = declare("Village").unwrap().contract_class();
    let (village, _) = class
        .deploy(@array![OWNER().into(), account.into(), setup::engine_class()])
        .unwrap();
    start_cheat_caller_address(village, PLAYER());
    IVillageDispatcher { contract_address: village }
}

/// The gas of a save of the first `tiles` of the largest layout at Town Hall `level`.
fn save_gas(level: u8, tiles: u32) -> u128 {
    let (layout, page) = largest_layout();
    let village = layout_village(level, page);
    let packed = encode_layout(layout.span().slice(0, tiles));
    let before = get_available_gas();
    village.save_layout(0, packed.span());
    let after = get_available_gas();
    assert(village.active_layout(PLAYER().into()).tiles.into() == tiles, 'Gas: saved');
    before - after
}

/// z63. `save_layout` of 8 tiles at 9 slots (level 1): the packing, the one call (`estate`), the
/// check in one pass and the walk, the one library call (the engine lays 8 tiles round the Town
/// Hall), the head and one felt written, `LayoutSaved`.
#[test]
fn test_gas_z63_save_layout_9() {
    report("z63_save_layout_9", save_gas(1, 8), CEILING_SAVE_LAYOUT_9);
}

/// z64. `save_layout` of 16 tiles at 17 slots (level 5): two felts.
#[test]
fn test_gas_z64_save_layout_17() {
    report("z64_save_layout_17", save_gas(5, 16), CEILING_SAVE_LAYOUT_17);
}

/// z65. `save_layout` of 26 tiles at 27 slots (level 10): three felts.
#[test]
fn test_gas_z65_save_layout_27() {
    report("z65_save_layout_27", save_gas(10, 26), CEILING_SAVE_LAYOUT_27);
}

/// z66. A later `activate_layout` of a saved slot: its head read, the active slot written, the
/// village already joined (#1330: its first activation joined it, `Matchmaker.join` mocked), no
/// call.
#[test]
fn test_gas_z66_activate_layout() {
    let (layout, page) = largest_layout();
    let village = layout_village(10, page);
    let pool: ContractAddress = 'NO MATCHMAKER'.try_into().unwrap();
    start_cheat_caller_address(village.contract_address, OWNER());
    IVillageAdminDispatcher { contract_address: village.contract_address }.set_matchmaker(pool);
    start_cheat_caller_address(village.contract_address, PLAYER());
    mock_call(pool, selector!("join"), (), 1);
    village.save_layout(0, encode_layout(layout.span()).span());
    village.activate_layout(0);
    let before = get_available_gas();
    village.activate_layout(0);
    let after = get_available_gas();
    report("z66_activate_layout", before - after, CEILING_ACTIVATE_LAYOUT);
}

/// z89. The first `activate_layout` (#1330): z66's work, the `joined` flag written, and the one
/// call, `Matchmaker.join` (`Village` its operator; the pool already holds two NPCs).
#[test]
fn test_gas_z89_first_activate_layout() {
    let matchmaker = matchmaker();
    let (layout, page) = largest_layout();
    let village = layout_village(10, page);
    start_cheat_caller_address(matchmaker.contract_address, OWNER());
    IMatchmakerAdminDispatcher { contract_address: matchmaker.contract_address }
        .set_operator(village.contract_address, true);
    stop_cheat_caller_address(matchmaker.contract_address);
    start_cheat_caller_address(village.contract_address, OWNER());
    IVillageAdminDispatcher { contract_address: village.contract_address }
        .set_matchmaker(matchmaker.contract_address);
    start_cheat_caller_address(village.contract_address, PLAYER());
    village.save_layout(0, encode_layout(layout.span()).span());
    let before = get_available_gas();
    village.activate_layout(0);
    let after = get_available_gas();
    assert(matchmaker.village(PLAYER()).status == 1, 'Gas: joined');
    report("z89_first_activate_layout", before - after, CEILING_FIRST_ACTIVATE_LAYOUT);
}

/// z67. `active_layout` of 26 tiles, the attack's one read: the active slot, the head, three felts.
#[test]
fn test_gas_z67_active_layout_view() {
    let (layout, page) = largest_layout();
    let village = layout_village(10, page);
    village.save_layout(0, encode_layout(layout.span()).span());
    let before = get_available_gas();
    let active = village.active_layout(PLAYER().into());
    let after = get_available_gas();
    assert(active.tiles == 26, 'Gas: 26 tiles');
    report("z67_active_layout_view", before - after, CEILING_ACTIVE_LAYOUT_VIEW);
}

// The attack v2 (#1190, B6)

/// The 26 stops of the defender's layout (`SFRFRFRFR`), the most a Town Hall at level 10 holds:
/// south of the Town Hall's south-east cell, in a block that touches no other cell of the Town
/// Hall, in the canonical order (relative to the Town Hall's south-west cell).
fn attack_cells() -> Array<(i32, i32)> {
    array![
        (1, -1), (2, -1), (1, -2), (3, -1), (2, -2), (1, -3), (0, -2), (4, -1), (3, -2), (2, -3),
        (1, -4), (0, -3), (-1, -2), (5, -1), (4, -2), (3, -3), (2, -4), (0, -4), (-1, -3), (-2, -2),
        (4, -3), (3, -4), (-1, -4), (-2, -3), (4, -4), (-2, -4),
    ]
}

fn attack_at(d: i32) -> u32 {
    if d >= 0 {
        CENTER + d.try_into().unwrap()
    } else {
        CENTER - (-d).try_into().unwrap()
    }
}

/// Every system of an attack, wired as deployed; the defender `village_at(0)` founded at Town Hall
/// level 10 with its 26 stops saved; `PLAYER` and the defender in the pool, the defender drawn by
/// `PLAYER`. The caller of `Arena` is `PLAYER`.
fn attack_world() -> (IArenaDispatcher, ContractAddress) {
    start_cheat_block_timestamp_global(START_MM);
    let (missions, account) = ledger();
    let (provider, _) = declare("MockVrfProvider")
        .unwrap()
        .contract_class()
        .deploy(@array![])
        .unwrap();
    let engine = setup::engine_class();
    let (village, _) = declare("Village")
        .unwrap()
        .contract_class()
        .deploy(@array![OWNER().into(), account.into(), engine])
        .unwrap();
    let (matchmaker, _) = declare("Matchmaker")
        .unwrap()
        .contract_class()
        .deploy(@array![OWNER().into(), missions.into(), account.into(), provider.into()])
        .unwrap();
    let (story, _) = declare("Story")
        .unwrap()
        .contract_class()
        .deploy(@array![OWNER().into(), account.into(), engine])
        .unwrap();
    let (arena, _) = declare("Arena")
        .unwrap()
        .contract_class()
        .deploy(
            @array![
                OWNER().into(), matchmaker.into(), village.into(), story.into(), provider.into(),
                engine,
            ],
        )
        .unwrap();
    start_cheat_caller_address(missions, OWNER());
    IMissionsDispatcher { contract_address: missions }.set_reporter(matchmaker, true);
    stop_cheat_caller_address(missions);
    start_cheat_caller_address(account, OWNER());
    IAccountDispatcher { contract_address: account }.set_reporter(matchmaker, true);
    stop_cheat_caller_address(account);
    start_cheat_caller_address(matchmaker, OWNER());
    let admin = IMatchmakerAdminDispatcher { contract_address: matchmaker };
    admin.set_operator(OWNER(), true);
    admin.set_operator(arena, true);
    let mm = IMatchmakerDispatcher { contract_address: matchmaker };
    let defender = village_at(0);
    mm.join(PLAYER());
    mm.join(defender);
    stop_cheat_caller_address(matchmaker);
    // The defender's village: Town Hall 10, its 26 stops
    let purse = Purse { cobbles: 0, xp: 0, estate: hall_byte(10, 0), shop: 0 };
    let slot = map_entry_address(selector!("accounts"), array![defender.into()].span());
    store_felts(account, slot, array![PursePacking::pack(purse)].span());
    let stock = map_entry_address(selector!("stock"), array![defender.into(), 0].span());
    store_felts(account, stock, array![stock_copies(26, stock_locate(17).unwrap().1)].span());
    let mut tiles: Array<LayoutTile> = array![];
    for (x, y) in attack_cells() {
        let x: u8 = (64 + x).try_into().unwrap();
        let y: u8 = (64 + y).try_into().unwrap();
        tiles.append(LayoutTile { plan: 17, orientation: 1, x, y });
    }
    start_cheat_caller_address(village, defender);
    IVillageDispatcher { contract_address: village }
        .save_layout(0, encode_layout(tiles.span()).span());
    stop_cheat_caller_address(village);
    // Both initial shields over; the defender drawn
    start_cheat_block_timestamp_global(START_MM + 3 * 86400);
    mm.release_shields(2);
    start_cheat_caller_address(matchmaker, PLAYER());
    start_cheat_transaction_hash_global('S1');
    assert(mm.search() == defender, 'not the defender');
    stop_cheat_caller_address(matchmaker);
    start_cheat_caller_address(arena, PLAYER());
    start_cheat_transaction_hash_global('A0');
    (IArenaDispatcher { contract_address: arena }, defender)
}

/// The started attack's deck forced to the 26 stops, in the order of `attack_cells`.
fn force_stops(arena: IArenaDispatcher) {
    let address = arena.contract_address;
    let player: felt252 = PLAYER().into();
    let mut attack = arena.attack(PLAYER());
    let mut word: felt252 = 0;
    let mut unit: felt252 = 1;
    let mut i: u32 = 0;
    while i != 26 {
        word += 17 * unit;
        unit *= 0x100;
        i += 1;
        if i == 31 || i == 26 {
            let key = array![player, attack.id.into(), 0];
            store_felts(
                address,
                map_entry_address(selector!("deck_plans"), key.span()),
                array![word].span(),
            );
        }
    }
    attack.size = 26;
    let slot = map_entry_address(selector!("attack_slots"), array![player].span());
    store_felts(address, slot, array![pack_attack(attack)].span());
}

/// z68. `Arena.start` on a layout of 26 tiles: the two calls (the layout's view of 3 felts,
/// `start_attack`), the VRF word, the deck of 32 ordered (32 extras' and swaps' Poseidons) and
/// written (2 felts), the board laid by one library call to `Engine` (the Town Hall's 4 cells),
/// the attack's slot, `AttackOpened` and three `TileDrawn`.
#[test]
fn test_gas_z68_arena_start() {
    let (arena, defender) = attack_world();
    let before = get_available_gas();
    arena.start(defender);
    let after = get_available_gas();
    assert(arena.attack(PLAYER()).size == 32, 'Gas: a deck of 32');
    report("z68_arena_start", before - after, CEILING_ARENA_START);
}

/// z69. A move of an attack: the slot and the page read, one library call to `Engine` (the stop
/// placed beside the Town Hall, the road it closes assessed), the slot written, `AttackPlayed` and
/// the next `TileDrawn`. No call.
#[test]
fn test_gas_z69_arena_move() {
    let (arena, defender) = attack_world();
    arena.start(defender);
    force_stops(arena);
    let before = get_available_gas();
    arena.play(false, 1, attack_at(1), attack_at(-1));
    let after = get_available_gas();
    assert(arena.attack(PLAYER()).played == 1, 'Gas: one move');
    report("z69_arena_move", before - after, CEILING_ARENA_MOVE);
}

/// z70. The end of an attack: its 26th move, the stars (3), `Matchmaker.settle` with the spoils
/// (`Account.grant`: 20 XP, an epic chest) and the report (`Missions.report_outcome`).
#[test]
fn test_gas_z70_arena_end() {
    let (arena, defender) = attack_world();
    arena.start(defender);
    force_stops(arena);
    let cells = attack_cells();
    let mut i: u32 = 0;
    while i != 25 {
        let (x, y) = *cells.at(i);
        arena.play(false, 1, attack_at(x), attack_at(y));
        i += 1;
    }
    let (x, y) = *cells.at(25);
    let before = get_available_gas();
    let stars = arena.play(false, 1, attack_at(x), attack_at(y));
    let after = get_available_gas();
    assert(stars == 3, 'Gas: 3 stars');
    report("z70_arena_end", before - after, CEILING_ARENA_END);
}

/// z71. A surrender after one move: the slot, `Matchmaker.settle` at 0 stars and the report.
#[test]
fn test_gas_z71_arena_surrender() {
    let (arena, defender) = attack_world();
    arena.start(defender);
    force_stops(arena);
    arena.play(false, 1, attack_at(1), attack_at(-1));
    let before = get_available_gas();
    arena.surrender();
    let after = get_available_gas();
    assert(arena.attack(PLAYER()).status == 3, 'Gas: surrendered');
    report("z71_arena_surrender", before - after, CEILING_ARENA_SURRENDER);
}

// Missions without the Challenge (#1191, B7)

fn milestones_of(systems: @Systems) -> IMissionsMilestonesDispatcher {
    IMissionsMilestonesDispatcher { contract_address: *systems.missions.contract_address }
}

/// z72. `claim_milestone` of day 13 (step 0): the day's slot, the daily list and its live quests,
/// the tutorial's slot (step 7) and the purse.
#[test]
fn test_gas_z72_claim_milestone_day() {
    let (systems, _, _) = cobbles_scenario();
    let milestones = milestones_of(@systems);
    let before = get_available_gas();
    milestones.claim_milestone(DAILY, COBBLES_DAY, 0);
    let after = get_available_gas();
    report("z72_claim_milestone_day", before - after, CEILING_CLAIM_MILESTONE_DAY);
}

/// z73. `claim_milestone` of week 1 (step 0): the week's slot, the weekly list, the purse.
#[test]
fn test_gas_z73_claim_milestone_week() {
    let (systems, _, _) = cobbles_scenario();
    let milestones = milestones_of(@systems);
    let before = get_available_gas();
    milestones.claim_milestone(WEEKLY, COBBLES_WEEK, 0);
    let after = get_available_gas();
    report("z73_claim_milestone_week", before - after, CEILING_CLAIM_MILESTONE_WEEK);
}

/// `PLAYER` with every step's fact, `Account`'s not read by `Missions` yet: the scenario's game
/// (step 2), the layout (1, kept by an earlier claim), the attacks and the day's milestone in the
/// tutorial's slot (3, 4, 7), a layout saved in a `FactsMock` wired as the `Village`, a chest
/// opened, a tile bought and 300 XP in `Account` (5, 6, 8).
fn tutorial_scenario() -> Systems {
    let (systems, _, _) = cobbles_scenario();
    let missions = systems.missions.contract_address;
    let class = declare("FactsMock").unwrap().contract_class();
    let (village, _) = class.deploy(@array![]).unwrap();
    IFactsMockDispatcher { contract_address: village }.set_facts(PLAYER().into(), 1);
    start_cheat_caller_address(missions, OWNER());
    milestones_of(@systems).set_village(village);
    let slot = map_entry_address(selector!("tutorials"), array![PLAYER().into()].span());
    store_felts(missions, slot, array![0x4d00].span());
    let account = systems.account.contract_address;
    let slot = map_entry_address(selector!("chests"), array![PLAYER().into()].span());
    store_felts(
        account,
        slot,
        array![ChestsPacking::pack(Chests { opened: 1, ..Default::default() })].span(),
    );
    let purse = systems.account.purse(PLAYER().into());
    let slot = map_entry_address(selector!("accounts"), array![PLAYER().into()].span());
    store_felts(
        account, slot, array![PursePacking::pack(Purse { shop: 8, xp: 300, ..purse })].span(),
    );
    start_cheat_caller_address(missions, PLAYER());
    systems
}

/// z74. `claim_tutorial_step(8)` with `Account`'s facts unknown: the record, `Account.facts` (a
/// view) and the purse, the two calls a step's claim makes at most.
#[test]
fn test_gas_z74_tutorial_two_calls() {
    let systems = tutorial_scenario();
    let milestones = milestones_of(@systems);
    let before = get_available_gas();
    milestones.claim_tutorial_step(8);
    let after = get_available_gas();
    assert(milestones.tutorial(PLAYER().into()).reached == 0xff, 'Gas: every fact');
    report("z74_tutorial_two_calls", before - after, CEILING_TUTORIAL_TWO_CALLS);
}

/// z89. `claim_tutorial_step(8)` with no fact known (the layout not read either): the record,
/// `Village.facts`, `Account.facts` and the purse, the purse's address read once.
#[test]
fn test_gas_z89_tutorial_three_calls() {
    let systems = tutorial_scenario();
    let missions = systems.missions.contract_address;
    let slot = map_entry_address(selector!("tutorials"), array![PLAYER().into()].span());
    store_felts(missions, slot, array![0x4c00].span());
    let milestones = milestones_of(@systems);
    let before = get_available_gas();
    milestones.claim_tutorial_step(8);
    let after = get_available_gas();
    assert(milestones.tutorial(PLAYER().into()).reached == 0xff, 'Gas: every fact');
    report("z89_tutorial_three_calls", before - after, CEILING_TUTORIAL_THREE_CALLS);
}

/// z75. `claim_tutorial_step(7)` once the facts are known: the slot and the purse, one call.
#[test]
fn test_gas_z75_tutorial_one_call() {
    let systems = tutorial_scenario();
    let milestones = milestones_of(@systems);
    milestones.claim_tutorial_step(8);
    let before = get_available_gas();
    milestones.claim_tutorial_step(7);
    let after = get_available_gas();
    report("z75_tutorial_one_call", before - after, CEILING_TUTORIAL_ONE_CALL);
}

/// z76. `list_quest` of a daily defined after the fresh set: its definition read, its copy and
/// the daily list written.
#[test]
fn test_gas_z76_list_quest() {
    let (systems, _, _) = cobbles_scenario();
    let missions = systems.missions.contract_address;
    start_cheat_caller_address(missions, OWNER());
    let schedule = QuestSchedule { start: 0, end: 0, duration: 86400, interval: 259200 };
    systems
        .missions
        .define_quest(
            17, schedule, array![QuestTask { task_id: 1, total: 2 }].span(), array![].span(),
        );
    let milestones = milestones_of(@systems);
    let before = get_available_gas();
    milestones.list_quest(17);
    let after = get_available_gas();
    report("z76_list_quest", before - after, CEILING_LIST_QUEST);
}

/// z77. `claim_weekly_credit` with no `Challenge`: z4's checks, then the bonus Cobbles to the
/// purse in place of the credit.
#[test]
fn test_gas_z77_weekly_bonus() {
    let (systems, _, cobbles) = cobbles_scenario();
    let missions = systems.missions.contract_address;
    start_cheat_caller_address(missions, OWNER());
    milestones_of(@systems).set_challenge_off(true);
    start_cheat_caller_address(missions, PLAYER());
    let before = get_available_gas();
    cobbles.claim_weekly_credit(COBBLES_WEEK);
    let after = get_available_gas();
    report("z77_weekly_bonus", before - after, CEILING_WEEKLY_BONUS);
}

/// A paid Challenge game over's tally (`paved::quests::encode`): 30 structures, 5 forests,
/// 20,050 points.
const FULL_TALLY: u128 = 0x80000000000000000000000000000000
    + 20050
    + 30 * 0x10000000000
    + 5 * 0x1000000000000;

/// The gas of `Missions.report_outcome` of a Challenge game over at `time`, from `Challenge`, after
/// the cobbles scenario's game over (day 13).
fn herald_challenge_gas(time: u64) -> u128 {
    let (systems, _, _) = cobbles_scenario();
    let missions = systems.missions.contract_address;
    start_cheat_block_timestamp_global(time);
    start_cheat_caller_address(missions, systems.challenge.contract_address);
    let outcome = Outcome { mode: MODE_CHALLENGE, tally: FULL_TALLY, ..Default::default() };
    let herald = IHeraldDispatcher { contract_address: missions };
    let before = get_available_gas();
    herald.report_outcome(ANYONE().into(), outcome.pack(), 0);
    let after = get_available_gas();
    before - after
}

/// z78. A Challenge game over's report on day 13, its live quests known: the entries built, the
/// day's and the week's slots, the two live reads, 4 dailies and 3 weeklies completed (the
/// milestones' two slots).
#[test]
fn test_gas_z78_herald_challenge_warm() {
    let gas = herald_challenge_gas(COBBLES_TIME + 60);
    report("z78_herald_challenge_warm", gas, CEILING_HERALD_CHALLENGE_WARM);
}

/// z79. z78 on day 14, the day's first report: its live dailies computed from the list and kept.
#[test]
fn test_gas_z79_herald_challenge_cold() {
    let gas = herald_challenge_gas(COBBLES_TIME + DAY);
    report("z79_herald_challenge_cold", gas, CEILING_HERALD_CHALLENGE_COLD);
}

/// z80 to z85. The new owner calls and views of `Missions`.
#[test]
fn test_gas_z80_to_z85_missions_wiring_and_views() {
    let (systems, _, _) = cobbles_scenario();
    let missions = systems.missions.contract_address;
    let milestones = milestones_of(@systems);
    start_cheat_caller_address(missions, OWNER());
    let before = get_available_gas();
    milestones.set_village(ANYONE());
    let after = get_available_gas();
    report("z80_set_village", before - after, CEILING_SET_VILLAGE);
    let before = get_available_gas();
    milestones.village();
    let after = get_available_gas();
    report("z81_village_view", before - after, CEILING_VILLAGE_VIEW);
    let before = get_available_gas();
    milestones.set_challenge_off(true);
    let after = get_available_gas();
    report("z82_set_challenge_off", before - after, CEILING_SET_CHALLENGE_OFF);
    let before = get_available_gas();
    milestones.challenge_off();
    let after = get_available_gas();
    report("z83_challenge_off_view", before - after, CEILING_CHALLENGE_OFF_VIEW);
    let before = get_available_gas();
    milestones.tutorial(PLAYER().into());
    let after = get_available_gas();
    report("z84_tutorial_view", before - after, CEILING_TUTORIAL_VIEW);
    let before = get_available_gas();
    let period = milestones.milestones(PLAYER().into(), DAILY, COBBLES_DAY);
    let after = get_available_gas();
    assert(period.done == 4, 'Gas: 4 dailies done');
    report("z85_milestones_view", before - after, CEILING_MILESTONES_VIEW);
}

/// z86. `Account`'s facts: the view (the chests' and the purse's slots).
#[test]
fn test_gas_z86_account_facts() {
    let systems = tutorial_scenario();
    let account = systems.account.contract_address;
    let before = get_available_gas();
    let facts = IFactsDispatcher { contract_address: account }.facts(PLAYER().into());
    let after = get_available_gas();
    assert(facts == 0x306, 'Gas: facts');
    report("z86_account_facts", before - after, CEILING_ACCOUNT_FACTS);
}

/// z88. `Village.facts` after a save: one read.
#[test]
fn test_gas_z88_village_facts() {
    let (layout, page) = largest_layout();
    let village = layout_village(1, page);
    village.save_layout(0, encode_layout(layout.span().slice(0, 8)).span());
    let facts = IFactsDispatcher { contract_address: village.contract_address };
    let before = get_available_gas();
    let value = facts.facts(PLAYER().into());
    let after = get_available_gas();
    assert(value == 1, 'Gas: a layout saved');
    report("z88_village_facts", before - after, CEILING_VILLAGE_FACTS);
}

// C1 (#1193, `Trial`): t1 the day's first start (the deck seed written, the player's id given), t2
// a later start of a known player, t3 a move (a0's open move, measured on `Trial` and on
// `Challenge` in the same test), t4 a game's end in its day (a surrender: the order, the best, the
// lead), t5 a claim of one day (one call, `Account`), t6 a discard (the queue drawn). Measured by
// CI's "Test game" job (test profile, snforge 0.64.0, PR #1275, run 47425929565, 2026-12-04),
// `Trial` at its fixed address (`TRIAL_ADDRESS`): t1 8,268,848, t2 7,472,369, t3 5,981,326
// (`Challenge`'s same move in that run 5,792,000), t4 2,046,655, t5 976,720, t6 2,774,522; + 5 %,
// rounded up.
pub const CEILING_TRIAL_START_FIRST: u128 = 8682291;
pub const CEILING_TRIAL_START: u128 = 7845988;
pub const CEILING_TRIAL_MOVE: u128 = 6280393;
pub const CEILING_TRIAL_END: u128 = 2148988;
pub const CEILING_TRIAL_CLAIM: u128 = 1025556;
pub const CEILING_TRIAL_DISCARD: u128 = 2913249;

/// The fixed addresses of the engine's host and of `Trial` in the gas tests: their draws, salted
/// with the caller, stay those of the figures whatever the class hashes.
const ENGINE_HOST_ADDRESS: felt252 = 'ENGINE_HOST_MOCK';
const TRIAL_ADDRESS: felt252 = 'TRIAL';

/// A Puzzle day of the gas tests and its context.
const TRIAL_DAY: u32 = 20_400;

fn trial_context() -> u64 {
    paved::trial::context::pack(
        paved::trial::context::Context {
            kind: paved::trial::context::KIND_PUZZLE, period: TRIAL_DAY, sub: 0,
        },
    )
}

/// `Trial` on `Engine` and the VRF mock, its `Account` set (a reporter of it), at the day's
/// second 100.
fn trial_world() -> (ContractAddress, ContractAddress) {
    start_cheat_block_timestamp_global(TRIAL_DAY.into() * 86_400 + 100);
    let account = setup::deploy("Account", array![OWNER().into()]);
    let class = declare("Trial").unwrap().contract_class();
    let calldata = array![OWNER().into(), setup::engine_class()];
    let (trial, _) = class.deploy_at(@calldata, TRIAL_ADDRESS.try_into().unwrap()).unwrap();
    setup::set_mock_vrf(trial);
    start_cheat_caller_address(trial, OWNER());
    paved::systems::trial::ITrialWiringDispatcher { contract_address: trial }.set_account(account);
    stop_cheat_caller_address(trial);
    start_cheat_caller_address(account, OWNER());
    IAccountDispatcher { contract_address: account }.set_reporter(trial, true);
    stop_cheat_caller_address(account);
    (trial, account)
}

fn trial_of(trial: ContractAddress) -> paved::systems::trial::ITrialDispatcher {
    paved::systems::trial::ITrialDispatcher { contract_address: trial }
}

/// `PLAYER` starts a Puzzle game of the day, in a transaction of its own; the gas of the call.
fn trial_start(trial: ContractAddress) -> (u32, u128) {
    next_tx();
    start_cheat_caller_address(trial, PLAYER());
    let before = get_available_gas();
    let game_id = trial_of(trial).start(trial_context());
    let after = get_available_gas();
    stop_cheat_caller_address(trial);
    next_tx();
    (game_id, before - after)
}

/// `PLAYER` surrenders `game_id`; the gas of the call.
fn trial_surrender(trial: ContractAddress, game_id: u32) -> u128 {
    next_tx();
    start_cheat_caller_address(trial, PLAYER());
    let before = get_available_gas();
    trial_of(trial).surrender(game_id);
    let after = get_available_gas();
    stop_cheat_caller_address(trial);
    next_tx();
    before - after
}

#[test]
fn test_gas_t1_trial_start_first_of_day() {
    let (trial, _) = trial_world();
    let (_, gas) = trial_start(trial);
    report("t1_trial_start_first_of_day", gas, CEILING_TRIAL_START_FIRST);
}

#[test]
fn test_gas_t2_trial_start() {
    let (trial, _) = trial_world();
    let (game_id, _) = trial_start(trial);
    trial_surrender(trial, game_id);
    let (_, gas) = trial_start(trial);
    report("t2_trial_start", gas, CEILING_TRIAL_START);
}

/// t3. a0's move (a road east of the starter, closing nothing, the queue drawn) on `Trial`, and the
/// same move on `Challenge` measured in this test for the comparison.
#[test]
fn test_gas_t3_trial_move_against_challenge() {
    let (trial, _) = trial_world();
    let (game_id, _) = trial_start(trial);
    let store = TestStoreTrait::new(trial);
    let game = store.game(game_id);
    let mut tile = store.tile(game, game.held_tile);
    tile.plan = Plan::RFFFRFFFR.into();
    store.set_tile(tile);
    next_tx();
    start_cheat_caller_address(trial, PLAYER());
    let before = get_available_gas();
    trial_of(trial).build(game_id, Orientation::North, CENTER + 1, CENTER);
    let gas = before - get_available_gas();
    stop_cheat_caller_address(trial);
    let s = ScenarioTrait::new();
    let challenge = s.build(Plan::RFFFRFFFR, Orientation::North, CENTER + 1, CENTER);
    println!("GAS t3_challenge_same_move: {}", challenge);
    report("t3_trial_move", gas, CEILING_TRIAL_MOVE);
}

/// t4. A game ended in its day by its player (a surrender of a game of 900): the completion order,
/// the player's first best of the day and the day's lead written.
#[test]
fn test_gas_t4_trial_end() {
    let (trial, _) = trial_world();
    let (game_id, _) = trial_start(trial);
    let store = TestStoreTrait::new(trial);
    let mut game = store.game(game_id);
    game.score = 900;
    store.set_game(game);
    let gas = trial_surrender(trial, game_id);
    report("t4_trial_end", gas, CEILING_TRIAL_END);
}

/// t5. The day's winner claims it the next day: one credit on `Account`.
#[test]
fn test_gas_t5_trial_claim() {
    let (trial, _) = trial_world();
    let (game_id, _) = trial_start(trial);
    trial_surrender(trial, game_id);
    start_cheat_block_timestamp_global((TRIAL_DAY.into() + 1) * 86_400 + 100);
    start_cheat_caller_address(trial, PLAYER());
    let puzzle = paved::systems::trial::IPuzzleDispatcher { contract_address: trial };
    let before = get_available_gas();
    puzzle.claim(array![TRIAL_DAY].span());
    let gas = before - get_available_gas();
    stop_cheat_caller_address(trial);
    report("t5_trial_claim", gas, CEILING_TRIAL_CLAIM);
}

/// t6. A discard of the tile in hand on `Trial`, the game going on (the queue drawn).
#[test]
fn test_gas_t6_trial_discard() {
    let (trial, _) = trial_world();
    let (game_id, _) = trial_start(trial);
    next_tx();
    start_cheat_caller_address(trial, PLAYER());
    let before = get_available_gas();
    trial_of(trial).discard(game_id);
    let gas = before - get_available_gas();
    stop_cheat_caller_address(trial);
    report("t6_trial_discard", gas, CEILING_TRIAL_DISCARD);
}

// C5 (#1197, `Voyage`): x1 the week's first open (its bag drawn, a board made: the camp and the
// winter's six landmark tiles written by one replay, the day's six cards), x2 a new board's open in
// a week with its bag, x3 a board's next day (the draw only), x4 a move (a0's: a straight road east
// of the camp, the same move as `Challenge`'s, measured in the same test), x5 a discard, x6 a claim
// (one call, `Account`, the level read with the credit). Measured on `Voyage`'s modules built alone
// with these tests (test profile, snforge 0.64.0, 2026-12-05; the whole crate's test build does not
// fit the build machine's memory rule): x1 35,307,486, x2 21,638,431, x3 2,943,689, x4 6,202,718
// (`Challenge`'s same move, a0, 5,792,000 in #1275's run), x5 1,959,155, x6 1,111,230; + 5 %,
// rounded up.
use paved::systems::voyage::{IVoyageAdminDispatcherTrait, IVoyageDispatcherTrait};

pub const CEILING_VOYAGE_OPEN_FIRST: u128 = 37072861;
pub const CEILING_VOYAGE_OPEN_BOARD: u128 = 22720353;
pub const CEILING_VOYAGE_OPEN_DAY: u128 = 3090874;
pub const CEILING_VOYAGE_MOVE: u128 = 6512854;
pub const CEILING_VOYAGE_DISCARD: u128 = 2057113;
pub const CEILING_VOYAGE_CLAIM: u128 = 1166792;

/// The Expedition's week of the gas tests (a winter) and the second `second` of its day `day`.
const VOYAGE_WEEK: u32 = 2_976;

fn voyage_time(day: u32) -> u64 {
    paved::schedule::clock::FIRST_MONDAY_S
        + VOYAGE_WEEK.into() * paved::schedule::clock::WEEK_S.into()
        + day.into() * paved::schedule::clock::DAY_S
        + 100
}

/// `Voyage` on `Engine` and a VRF provider of one word, its `Account` set (a reporter of it), at
/// the week's first day.
fn voyage_world() -> (ContractAddress, ContractAddress) {
    start_cheat_block_timestamp_global(voyage_time(0));
    let account = voyage_deploy("Account", array![OWNER().into()]);
    let engine = (*declare("Engine").unwrap().contract_class().class_hash).into();
    let voyage = voyage_deploy("Voyage", array![OWNER().into(), engine]);
    let vrf = voyage_deploy("FixedVrfProvider", array!['VOYAGE WORD']);
    start_cheat_caller_address(voyage, OWNER());
    let admin = paved::systems::voyage::IVoyageAdminDispatcher { contract_address: voyage };
    admin.set_vrf_provider(vrf);
    admin.set_account(account);
    stop_cheat_caller_address(voyage);
    start_cheat_caller_address(account, OWNER());
    IAccountDispatcher { contract_address: account }.set_reporter(voyage, true);
    stop_cheat_caller_address(account);
    (voyage, account)
}

fn voyage_deploy(name: ByteArray, calldata: Array<felt252>) -> ContractAddress {
    let (address, _) = declare(name).unwrap().contract_class().deploy(@calldata).unwrap();
    address
}

fn voyage_of(voyage: ContractAddress) -> paved::systems::voyage::IVoyageDispatcher {
    paved::systems::voyage::IVoyageDispatcher { contract_address: voyage }
}

/// `who` opens its board of the week, in a transaction of its own; the gas of the call.
fn voyage_open(voyage: ContractAddress, who: ContractAddress) -> u128 {
    next_tx();
    start_cheat_caller_address(voyage, who);
    let before = get_available_gas();
    voyage_of(voyage).open(VOYAGE_WEEK);
    let gas = before - get_available_gas();
    stop_cheat_caller_address(voyage);
    next_tx();
    gas
}

/// The lowest card of `who`'s hand.
fn voyage_held(voyage: ContractAddress, who: ContractAddress) -> u8 {
    let hand = voyage_of(voyage).board(who, VOYAGE_WEEK).hand.hand;
    let mut card: u8 = 0;
    let mut bit: u64 = 1;
    while hand & bit == 0 {
        card += 1;
        bit *= 2;
    }
    card
}

/// Writes the week's bag: every card `RFFFRFFFR` (before its first draw, so the open keeps it).
fn voyage_straights(voyage: ContractAddress) {
    let mut codes: Array<u8> = array![];
    let mut n: u32 = 0;
    while n != 42 {
        codes.append(10);
        n += 1;
    }
    let slot = map_entry_address(
        selector!("bags"),
        array![paved::schedule::clock::KIND_EXPEDITION.into(), VOYAGE_WEEK.into()].span(),
    );
    store_felts(voyage, slot, array![paved::ration::rules::pack(codes.span())].span());
}

#[test]
fn test_gas_x1_voyage_open_first_of_week() {
    let (voyage, _) = voyage_world();
    report(
        "x1_voyage_open_first_of_week", voyage_open(voyage, PLAYER()), CEILING_VOYAGE_OPEN_FIRST,
    );
}

#[test]
fn test_gas_x2_voyage_open_board() {
    let (voyage, _) = voyage_world();
    voyage_open(voyage, 'OTHER'.try_into().unwrap());
    report("x2_voyage_open_board", voyage_open(voyage, PLAYER()), CEILING_VOYAGE_OPEN_BOARD);
}

#[test]
fn test_gas_x3_voyage_open_day() {
    let (voyage, _) = voyage_world();
    voyage_open(voyage, PLAYER());
    start_cheat_block_timestamp_global(voyage_time(1));
    report("x3_voyage_open_day", voyage_open(voyage, PLAYER()), CEILING_VOYAGE_OPEN_DAY);
}

/// x4. a0's move on a board (a straight road east of the camp, closing nothing), and the same move
/// on `Challenge` measured in this test for the comparison.
#[test]
fn test_gas_x4_voyage_move_against_challenge() {
    let (voyage, _) = voyage_world();
    voyage_straights(voyage);
    voyage_open(voyage, PLAYER());
    let card = voyage_held(voyage, PLAYER());
    start_cheat_caller_address(voyage, PLAYER());
    let before = get_available_gas();
    voyage_of(voyage).play(card, 1, CENTER + 1, CENTER);
    let gas = before - get_available_gas();
    stop_cheat_caller_address(voyage);
    let s = ScenarioTrait::new();
    let challenge = s.build(Plan::RFFFRFFFR, Orientation::North, CENTER + 1, CENTER);
    println!("GAS x4_challenge_same_move: {}", challenge);
    report("x4_voyage_move", gas, CEILING_VOYAGE_MOVE);
}

#[test]
fn test_gas_x5_voyage_discard() {
    let (voyage, _) = voyage_world();
    voyage_open(voyage, PLAYER());
    let card = voyage_held(voyage, PLAYER());
    start_cheat_caller_address(voyage, PLAYER());
    let before = get_available_gas();
    voyage_of(voyage).play(card, 0, 0, 0);
    let gas = before - get_available_gas();
    stop_cheat_caller_address(voyage);
    report("x5_voyage_discard", gas, CEILING_VOYAGE_DISCARD);
}

/// x6. A Cartographer's claim the next week, at level 3: one call to `Account`.
#[test]
fn test_gas_x6_voyage_claim() {
    let (voyage, account) = voyage_world();
    voyage_open(voyage, PLAYER());
    let mut board = voyage_of(voyage).board(PLAYER(), VOYAGE_WEEK);
    board.total = 10_000;
    let slot = map_entry_address(
        selector!("boards"),
        array![paved::schedule::clock::KIND_EXPEDITION.into(), PLAYER().into(), VOYAGE_WEEK.into()]
            .span(),
    );
    store_felts(voyage, slot, array![paved::expedition::packing::BoardPacking::pack(board)].span());
    let purse = paved::systems::account::Purse { cobbles: 0, xp: 300, estate: 0, shop: 0 };
    let slot = map_entry_address(selector!("accounts"), array![PLAYER().into()].span());
    store_felts(account, slot, array![paved::purse::packing::PursePacking::pack(purse)].span());
    start_cheat_block_timestamp_global(voyage_time(7));
    start_cheat_caller_address(voyage, PLAYER());
    let before = get_available_gas();
    voyage_of(voyage).claim(VOYAGE_WEEK);
    let gas = before - get_available_gas();
    stop_cheat_caller_address(voyage);
    report("x6_voyage_claim", gas, CEILING_VOYAGE_CLAIM);
}

// C6 (#1198, `Masterpiece`): mp1 the week's first open (a board made, the day's cards drawn), mp2 a
// new board's open on a day whose cards are drawn, mp3 a board's next day, mp4 a move closing
// nothing (a0's straight road east of the starter, as x4), mp5 a move closing the starter's city
// (the best read from the closing, improved; not counted: the histogram untouched), mp6 the same
// move on a board whose counted best it beats (its counter taken out of the histogram), mp7 a
// discard whose bucket stays (asserted: no histogram felt touched), mp8 a discard whose bucket
// moves to the felt below (two counters, two felts), mp9 a claim (the 8 felts read, one call to
// `Account`), mp10 to mp13 the costliest move of each week of `contracts/fixtures/masterpiece.json`
// (a city, a road, a crowned wonder, a forest), replayed from the fixture's words. Measured on the
// Masterpiece's modules built alone with these tests (test profile, snforge 0.64.0; the whole
// crate's test build does not fit the build machine's memory rule, 2026-12-05): mp1 11,661,182, mp2
// 3,052,419, mp3 1,334,359, mp4 5,325,685 (`Challenge`'s same move, a0, 5,792,000 in #1275's run;
// `Voyage`'s x4 6,202,718), mp5 6,137,961, mp6 6,360,414 (mp5 + 222,453: one felt of the
// histogram), mp7 1,459,462 (2026-12-07), mp8 2,178,748 (mp7 + 719,286: two counters, two felts),
// mp9 4,988,079, mp10 11,525,504, mp11 12,768,324, mp12 24,150,330, mp13 24,265,578 (the weeks:
// 679,235,118, 688,940,432, 807,787,229 and 736,764,922 in all); + 5 %, rounded up.
use paved::systems::masterpiece::{IMasterpieceAdminDispatcherTrait, IMasterpieceDispatcherTrait};

pub const CEILING_MP_OPEN_FIRST: u128 = 12244242;
pub const CEILING_MP_OPEN_BOARD: u128 = 3205040;
pub const CEILING_MP_OPEN_DAY: u128 = 1401077;
pub const CEILING_MP_MOVE: u128 = 5591970;
pub const CEILING_MP_CLOSE: u128 = 6444860;
pub const CEILING_MP_CLOSE_COUNTED: u128 = 6678435;
pub const CEILING_MP_DISCARD: u128 = 1532436;
pub const CEILING_MP_DISCARD_BUCKET: u128 = 2287686;
pub const CEILING_MP_CLAIM: u128 = 5237483;
pub const CEILING_MP_WEEK_CITY: u128 = 12101780;
pub const CEILING_MP_WEEK_ROAD: u128 = 13406741;
pub const CEILING_MP_WEEK_WONDER: u128 = 25357847;
pub const CEILING_MP_WEEK_FOREST: u128 = 25478857;
pub const CEILING_MP_NINE_WONDERS: u128 = 59836117;
pub const CEILING_MP_CLOSING_CHECKED: u128 = 73251793;

/// The Masterpiece's week of the gas tests (a winter: the city).
const MP_WEEK: u32 = 2_976;

fn mp_time(week: u32, day: u32) -> u64 {
    paved::schedule::clock::FIRST_MONDAY_S
        + week.into() * paved::schedule::clock::WEEK_S.into()
        + day.into() * paved::schedule::clock::DAY_S
        + 100
}

/// `Masterpiece` on `Engine` and a VRF provider of one word, its `Account` set (a reporter of
/// it), at `week`'s first day.
fn mp_world(week: u32) -> (ContractAddress, ContractAddress, ContractAddress) {
    start_cheat_block_timestamp_global(mp_time(week, 0));
    let account = mp_deploy("Account", array![OWNER().into()]);
    let engine = (*declare("Engine").unwrap().contract_class().class_hash).into();
    let masterpiece = mp_deploy("Masterpiece", array![OWNER().into(), engine]);
    let vrf = mp_deploy("FixedVrfProvider", array!['MASTERPIECE WORD']);
    start_cheat_caller_address(masterpiece, OWNER());
    let admin = paved::systems::masterpiece::IMasterpieceAdminDispatcher {
        contract_address: masterpiece,
    };
    admin.set_vrf_provider(vrf);
    admin.set_account(account);
    stop_cheat_caller_address(masterpiece);
    start_cheat_caller_address(account, OWNER());
    IAccountDispatcher { contract_address: account }.set_reporter(masterpiece, true);
    stop_cheat_caller_address(account);
    (masterpiece, account, vrf)
}

fn mp_deploy(name: ByteArray, calldata: Array<felt252>) -> ContractAddress {
    let (address, _) = declare(name).unwrap().contract_class().deploy(@calldata).unwrap();
    address
}

fn mp_of(masterpiece: ContractAddress) -> paved::systems::masterpiece::IMasterpieceDispatcher {
    paved::systems::masterpiece::IMasterpieceDispatcher { contract_address: masterpiece }
}

/// `who` opens its board of `week`, in a transaction of its own; the gas of the call.
fn mp_open(masterpiece: ContractAddress, who: ContractAddress, week: u32) -> u128 {
    next_tx();
    start_cheat_caller_address(masterpiece, who);
    let before = get_available_gas();
    mp_of(masterpiece).open(week);
    let gas = before - get_available_gas();
    stop_cheat_caller_address(masterpiece);
    next_tx();
    gas
}

/// `who`'s move on its board; the gas of the call.
fn mp_play(
    masterpiece: ContractAddress, who: ContractAddress, orientation: u8, x: u32, y: u32,
) -> u128 {
    start_cheat_caller_address(masterpiece, who);
    let before = get_available_gas();
    mp_of(masterpiece).play(orientation, x, y);
    let gas = before - get_available_gas();
    stop_cheat_caller_address(masterpiece);
    gas
}

/// Writes Monday's cards: twelve of `plan` (before their first draw, so the open keeps them).
fn mp_cards(masterpiece: ContractAddress, plan: u8) {
    let mut codes: Array<u8> = array![];
    let mut n: u32 = 0;
    while n != 12 {
        codes.append(plan);
        n += 1;
    }
    let slot = map_entry_address(
        selector!("day_bags"),
        array![paved::schedule::clock::KIND_MASTERPIECE.into(), MP_WEEK.into(), 0].span(),
    );
    store_felts(masterpiece, slot, array![paved::ration::rules::pack(codes.span())].span());
}

/// Writes `who`'s board with a counted best of `points` (size 9) and its counter in the histogram.
fn mp_counted(masterpiece: ContractAddress, who: ContractAddress, points: u32) {
    let mut board = mp_of(masterpiece).board(who, MP_WEEK);
    let bucket = paved::masterpiece::rules::bucket_of(points);
    board.points = points;
    board.size = 9;
    board.bucket = bucket + 1;
    let slot = map_entry_address(
        selector!("masterpieces"), array![who.into(), MP_WEEK.into()].span(),
    );
    store_felts(
        masterpiece, slot, array![paved::masterpiece::packing::BoardPacking::pack(board)].span(),
    );
    let (index, _, _) = paved::masterpiece::histogram::slot_of(bucket);
    let slot = map_entry_address(
        selector!("histograms"), array![MP_WEEK.into(), index.into()].span(),
    );
    store_felts(
        masterpiece, slot, array![paved::masterpiece::histogram::moved(0, bucket, true)].span(),
    );
}

#[test]
fn test_gas_mp1_masterpiece_open_first_of_week() {
    let (masterpiece, _, _) = mp_world(MP_WEEK);
    report(
        "mp1_masterpiece_open_first",
        mp_open(masterpiece, PLAYER(), MP_WEEK),
        CEILING_MP_OPEN_FIRST,
    );
}

#[test]
fn test_gas_mp2_masterpiece_open_board() {
    let (masterpiece, _, _) = mp_world(MP_WEEK);
    mp_open(masterpiece, 'OTHER'.try_into().unwrap(), MP_WEEK);
    report(
        "mp2_masterpiece_open_board",
        mp_open(masterpiece, PLAYER(), MP_WEEK),
        CEILING_MP_OPEN_BOARD,
    );
}

#[test]
fn test_gas_mp3_masterpiece_open_day() {
    let (masterpiece, _, _) = mp_world(MP_WEEK);
    mp_open(masterpiece, PLAYER(), MP_WEEK);
    mp_open(masterpiece, 'OTHER'.try_into().unwrap(), MP_WEEK);
    start_cheat_block_timestamp_global(mp_time(MP_WEEK, 1));
    mp_open(masterpiece, 'OTHER'.try_into().unwrap(), MP_WEEK);
    report(
        "mp3_masterpiece_open_day", mp_open(masterpiece, PLAYER(), MP_WEEK), CEILING_MP_OPEN_DAY,
    );
}

/// mp4. a0's move on a board (a straight road east of the starter, closing nothing).
#[test]
fn test_gas_mp4_masterpiece_move() {
    let (masterpiece, _, _) = mp_world(MP_WEEK);
    mp_cards(masterpiece, 10);
    mp_open(masterpiece, PLAYER(), MP_WEEK);
    report(
        "mp4_masterpiece_move",
        mp_play(masterpiece, PLAYER(), 1, CENTER + 1, CENTER),
        CEILING_MP_MOVE,
    );
}

/// mp5. `FFFFFFCFF` north of the starter closes its city (2 nodes, 419 points): the best improves,
/// not counted.
#[test]
fn test_gas_mp5_masterpiece_close() {
    let (masterpiece, _, _) = mp_world(MP_WEEK);
    mp_cards(masterpiece, 8);
    mp_open(masterpiece, PLAYER(), MP_WEEK);
    let gas = mp_play(masterpiece, PLAYER(), 1, CENTER, CENTER + 1);
    assert_eq!(mp_of(masterpiece).board(PLAYER(), MP_WEEK).points, 419);
    report("mp5_masterpiece_close", gas, CEILING_MP_CLOSE);
}

/// mp6. mp5's move on a board whose counted best (100 points, 9 tiles) it beats: the best
/// improves, its counter leaves the histogram (one felt read and written).
#[test]
fn test_gas_mp6_masterpiece_close_counted() {
    let (masterpiece, _, _) = mp_world(MP_WEEK);
    mp_cards(masterpiece, 8);
    mp_open(masterpiece, PLAYER(), MP_WEEK);
    mp_counted(masterpiece, PLAYER(), 100);
    let gas = mp_play(masterpiece, PLAYER(), 1, CENTER, CENTER + 1);
    assert_eq!(mp_of(masterpiece).board(PLAYER(), MP_WEEK).bucket, 0);
    report("mp6_masterpiece_close_counted", gas, CEILING_MP_CLOSE_COUNTED);
}

/// mp7. A discard on a counted board of 2,120 points (bucket 35, from 2,070): a score of 2,070
/// after it, the same bucket, so no histogram felt is read or written. The baseline of mp8.
#[test]
fn test_gas_mp7_masterpiece_discard() {
    let (masterpiece, _, _) = mp_world(MP_WEEK);
    mp_open(masterpiece, PLAYER(), MP_WEEK);
    mp_counted(masterpiece, PLAYER(), 2_120);
    let kept = mp_of(masterpiece).board(PLAYER(), MP_WEEK).bucket;
    assert_eq!(kept, paved::masterpiece::rules::bucket_of(2_120) + 1);
    let gas = mp_play(masterpiece, PLAYER(), 0, 0, 0);
    let board = mp_of(masterpiece).board(PLAYER(), MP_WEEK);
    assert_eq!(paved::masterpiece::rules::score_of(board.points, board.discards), 2_070);
    assert_eq!(board.bucket, kept);
    report("mp7_masterpiece_discard", gas, CEILING_MP_DISCARD);
}

/// mp8. A discard on a counted board at bucket 12's bound (680 points, the second felt): 630,
/// bucket 10, in the first felt (two counters, two felts).
#[test]
fn test_gas_mp8_masterpiece_discard_bucket() {
    let (masterpiece, _, _) = mp_world(MP_WEEK);
    mp_open(masterpiece, PLAYER(), MP_WEEK);
    let bound = paved::masterpiece::rules::bound_of(12);
    mp_counted(masterpiece, PLAYER(), bound);
    let gas = mp_play(masterpiece, PLAYER(), 0, 0, 0);
    assert_eq!(mp_of(masterpiece).board(PLAYER(), MP_WEEK).bucket, 11);
    report("mp8_masterpiece_discard_bucket", gas, CEILING_MP_DISCARD_BUCKET);
}

/// mp9. A counted board's claim the next week: the 8 felts read, one call to `Account`.
#[test]
fn test_gas_mp9_masterpiece_claim() {
    let (masterpiece, _, _) = mp_world(MP_WEEK);
    mp_open(masterpiece, PLAYER(), MP_WEEK);
    mp_counted(masterpiece, PLAYER(), 1_000);
    start_cheat_block_timestamp_global(mp_time(MP_WEEK + 1, 0));
    start_cheat_caller_address(masterpiece, PLAYER());
    let before = get_available_gas();
    mp_of(masterpiece).claim(MP_WEEK);
    let gas = before - get_available_gas();
    stop_cheat_caller_address(masterpiece);
    report("mp9_masterpiece_claim", gas, CEILING_MP_CLAIM);
}

#[derive(Drop, Serde)]
struct MasterpieceGasFixture {
    buckets: Array<u32>,
    ranks: Array<u32>,
    tiers: Array<u32>,
    version: u32,
    weeks: Array<u64>,
}

/// Week `which` of the fixture replayed (its words, opens and moves): the gas of its costliest
/// move, and of all its moves. The week's figures (the costliest move's index, the sum) are
/// printed beside it.
fn mp_week(which: u32) -> u128 {
    let fixture = FileParser::<
        MasterpieceGasFixture,
    >::parse_json(@FileTrait::new("fixtures/masterpiece.json"))
        .unwrap();
    let weeks = fixture.weeks.span();
    let mut pos: u32 = 0;
    let mut count: u32 = 0;
    while count != which {
        let n: u32 = (*weeks[pos + 2]).try_into().unwrap();
        pos += 3 + 9 * n;
        count += 1;
    }
    let week: u32 = (*weeks[pos]).try_into().unwrap();
    let trial: felt252 = (*weeks[pos + 1]).into();
    let n: u32 = (*weeks[pos + 2]).try_into().unwrap();
    let (masterpiece, _, vrf) = mp_world(week);
    let mut worst: u128 = 0;
    let mut worst_at: u32 = 0;
    let mut sum: u128 = 0;
    let mut index: u32 = 0;
    while index != n {
        let e = pos + 3 + 9 * index;
        if *weeks[e] == 0 {
            let day: u32 = (*weeks[e + 1]).try_into().unwrap();
            start_cheat_block_timestamp_global(mp_time(week, day));
            let word = core::poseidon::poseidon_hash_span(
                array![week.into(), day.into(), trial].span(),
            );
            store_felts(vrf, selector!("word"), array![word].span());
            sum += mp_open(masterpiece, PLAYER(), week);
        } else {
            let gas = mp_play(
                masterpiece,
                PLAYER(),
                (*weeks[e + 1]).try_into().unwrap(),
                (*weeks[e + 2]).try_into().unwrap(),
                (*weeks[e + 3]).try_into().unwrap(),
            );
            sum += gas;
            if gas > worst {
                worst = gas;
                worst_at = index;
            }
        }
        index += 1;
    }
    println!("GAS mp_week_{}: the costliest move, entry {}; the week, {}", which, worst_at, sum);
    worst
}

#[test]
fn test_gas_mp10_masterpiece_week_city() {
    report("mp10_masterpiece_week_city", mp_week(0), CEILING_MP_WEEK_CITY);
}

#[test]
fn test_gas_mp11_masterpiece_week_road() {
    report("mp11_masterpiece_week_road", mp_week(1), CEILING_MP_WEEK_ROAD);
}

#[test]
fn test_gas_mp12_masterpiece_week_wonder() {
    report("mp12_masterpiece_week_wonder", mp_week(2), CEILING_MP_WEEK_WONDER);
}

#[test]
fn test_gas_mp13_masterpiece_week_forest() {
    report("mp13_masterpiece_week_forest", mp_week(3), CEILING_MP_WEEK_FOREST);
}

// The crowned wonder's constructs on real moves (#1198, proposal 2; `masterpiece.md`, "The crowned
// wonder"; the proved bounds are `masterpiece::crowns`'s `test_bound_*`): a summer board, each
// move's card written in hand. A week holds at most 42 wonder tiles (the deck's 6, twelve cards a
// day drawn without repeat): a connector south of the starter, then a block of 7 x 6 `WFFFFFFFF` (x
// -3 to 3, y -7 to -2), its cell (0, -4) laid last: mp14, the move that completes 9 wonders at once
// (the laid one and the 8 around it, each crowned from its nine tiles) with 42 stored, 20 complete.
// Then a road along the starter's row, closed by its west cap: mp15, a closing of 9 nodes that
// would lift the best, on no wonder's tiles, checked against the 17 complete wonders within its
// reach (9 tiles each). The board's best stays (900, 9): the parity of the construct with
// game-core's `masterpieceOf`. Measured as mp1 to mp13: mp14 56,986,778 (22,595,690 with the crowns
// read as none: 3.80 M a crown here), mp15 69,763,612 (14,378,445 with no wonder checked: 3.26 M a
// check here); + 5 %, rounded up.
const MP_SUMMER: u32 = 2_978;

/// The construct's moves: plan code, orientation, x + 10, y + 10 (from the starter).
fn mp_worst_moves() -> Span<u32> {
    array![
        4, 1, 10, 9, 18, 1, 10, 8, 18, 1, 11, 8, 18, 1, 9, 8, 18, 1, 10, 7, 18, 1, 12, 8, 18, 1, 11,
        7, 18, 1, 8, 8, 18, 1, 9, 7, 18, 1, 13, 8, 18, 1, 12, 7, 18, 1, 11, 6, 18, 1, 7, 8, 18, 1,
        8, 7, 18, 1, 9, 6, 18, 1, 13, 7, 18, 1, 12, 6, 18, 1, 11, 5, 18, 1, 7, 7, 18, 1, 8, 6, 18,
        1, 9, 5, 18, 1, 13, 6, 18, 1, 12, 5, 18, 1, 10, 5, 18, 1, 11, 4, 18, 1, 7, 6, 18, 1, 8, 5,
        18, 1, 9, 4, 18, 1, 13, 5, 18, 1, 12, 4, 18, 1, 10, 4, 18, 1, 11, 3, 18, 1, 7, 5, 18, 1, 8,
        4, 18, 1, 9, 3, 18, 1, 13, 4, 18, 1, 12, 3, 18, 1, 10, 3, 18, 1, 7, 4, 18, 1, 8, 3, 18, 1,
        13, 3, 18, 1, 7, 3, 18, 1, 10, 6, 10, 1, 11, 10, 10, 1, 12, 10, 10, 1, 13, 10, 10, 1, 9, 10,
        10, 1, 8, 10, 10, 1, 7, 10, 3, 2, 14, 10, 3, 4, 6, 10,
    ]
        .span()
}

/// Lays `plan` from the hand of `who`'s summer board (the card written in hand, Monday's cards all
/// `plan`); the gas of the move.
fn mp_lay(
    masterpiece: ContractAddress, who: ContractAddress, plan: u8, o: u8, x: u32, y: u32,
) -> u128 {
    let mut codes: Array<u8> = array![];
    let mut n: u32 = 0;
    while n != 12 {
        codes.append(plan);
        n += 1;
    }
    let cards = map_entry_address(
        selector!("day_bags"),
        array![paved::schedule::clock::KIND_MASTERPIECE.into(), MP_SUMMER.into(), 0].span(),
    );
    store_felts(masterpiece, cards, array![paved::ration::rules::pack(codes.span())].span());
    let mut board = mp_of(masterpiece).board(who, MP_SUMMER);
    board.hand = 1;
    board.gone = 1;
    let slot = map_entry_address(
        selector!("masterpieces"), array![who.into(), MP_SUMMER.into()].span(),
    );
    store_felts(
        masterpiece, slot, array![paved::masterpiece::packing::BoardPacking::pack(board)].span(),
    );
    mp_play(masterpiece, who, o, CENTER + x - 10, CENTER + y - 10)
}

/// The construct played up to move `upto` (excluded); the gas of move `upto`.
fn mp_worst(upto: u32) -> u128 {
    let (masterpiece, _, _) = mp_world(MP_SUMMER);
    mp_open(masterpiece, PLAYER(), MP_SUMMER);
    let moves = mp_worst_moves();
    let mut at: u32 = 0;
    let mut gas: u128 = 0;
    while at <= upto {
        let m = 4 * at;
        let plan: u8 = (*moves[m]).try_into().unwrap();
        let o: u8 = (*moves[m + 1]).try_into().unwrap();
        gas = mp_lay(masterpiece, PLAYER(), plan, o, *moves[m + 2], *moves[m + 3]);
        at += 1;
    }
    let board = mp_of(masterpiece).board(PLAYER(), MP_SUMMER);
    assert_eq!((board.points, board.size), (900, 9));
    gas
}

#[test]
fn test_gas_mp14_masterpiece_nine_wonders_completed() {
    report("mp14_masterpiece_nine_wonders_completed", mp_worst(42), CEILING_MP_NINE_WONDERS);
}

#[test]
fn test_gas_mp15_masterpiece_closing_checked_against_wonders() {
    report("mp15_masterpiece_closing_checked", mp_worst(50), CEILING_MP_CLOSING_CHECKED);
}

// C2 (#1194, `Tournament`): v1 a registration (the league read once, the group's counter), v2 the
// draw of a week of nine groups of 16 (nine blocks: nine shuffles, nine group slots), v3 an
// entry in round 1 (the seat from the index, no match to resolve), v4 an entry in round 2 (the
// round-1 match resolved from its two games), v5 a record, v6 a claim (the last match resolved,
// one credit). Each remote call is to a stand-in (`StandingMock`, `PurseMock`, `FixedVrfProvider`),
// so a figure is the Tournament's own and one call; `Matchmaker.league`, `Account.credit` and a VRF
// draw are measured by their own tests (m-league, the claims, CHALLENGE-VRF). Measured on the
// Tournament's modules built alone with this file's tests (test profile, snforge 0.64.0,
// 2026-12-05; the whole crate's test build does not fit the build machine's memory rule): v1
// 1,065,920, v2 4,894,892, v3 1,442,973, v4 1,945,659, v5 674,720, v6 1,277,223 (release: 610,080,
// 2,303,901, 599,163, 758,129, 368,770, 720,593); + 5 %, rounded up.
pub const CEILING_TOURNAMENT_REGISTER: u128 = 1119216;
pub const CEILING_TOURNAMENT_DRAW: u128 = 5139637;
pub const CEILING_TOURNAMENT_ENTER_FIRST: u128 = 1515122;
pub const CEILING_TOURNAMENT_ENTER_RESOLVE: u128 = 2042942;
pub const CEILING_TOURNAMENT_RECORD: u128 = 708456;
pub const CEILING_TOURNAMENT_CLAIM: u128 = 1341085;

/// The Tournament's week in the gas tests and its first second (the default calendar's Monday).
const TOURNAMENT_WEEK: u32 = 3_000;

fn tournament_day(day: u8, second: u64) -> u64 {
    paved::schedule::clock::FIRST_MONDAY_S
        + TOURNAMENT_WEEK.into() * paved::schedule::clock::WEEK_S.into()
        + day.into() * paved::schedule::clock::DAY_S
        + second
}

fn tournament_player(k: u32) -> ContractAddress {
    ('PLAYER' + k.into()).try_into().unwrap()
}

fn tournament_trial() -> ContractAddress {
    'TRIAL'.try_into().unwrap()
}

/// `Tournament` wired to its stand-ins, `TRIAL` its `Trial`, on the week's day 0.
fn tournament_world() -> (ContractAddress, ContractAddress) {
    start_cheat_block_timestamp_global(tournament_day(0, 100));
    let standing = setup::deploy("StandingMock", array![]);
    let purse = setup::deploy("PurseMock", array![]);
    let vrf = setup::deploy("FixedVrfProvider", array!['WORD']);
    let tournament = setup::deploy("Tournament", array![OWNER().into()]);
    let wiring = paved::systems::tournament::ITournamentWiringDispatcher {
        contract_address: tournament,
    };
    start_cheat_caller_address(tournament, OWNER());
    wiring.set_trial(tournament_trial());
    wiring.set_matchmaker(standing);
    wiring.set_account(purse);
    wiring.set_vrf_provider(vrf);
    stop_cheat_caller_address(tournament);
    (tournament, standing)
}

fn tournament_of(tournament: ContractAddress) -> paved::systems::tournament::ITournamentDispatcher {
    paved::systems::tournament::ITournamentDispatcher { contract_address: tournament }
}

/// Players `from` to `to - 1` register in `group`.
fn tournament_register(
    tournament: ContractAddress, standing: ContractAddress, group: u8, from: u32, to: u32,
) {
    let league = if group == 0 {
        0
    } else {
        3 * group - 2
    };
    let mut k = from;
    while k < to {
        paved::mocks::standing::IStandingMockDispatcher { contract_address: standing }
            .set_league(tournament_player(k), league);
        start_cheat_caller_address(tournament, tournament_player(k));
        tournament_of(tournament).register();
        k += 1;
    }
    stop_cheat_caller_address(tournament);
}

fn tournament_draw(tournament: ContractAddress) {
    start_cheat_block_timestamp_global(tournament_day(1, 10));
    next_tx();
    tournament_of(tournament).draw(TOURNAMENT_WEEK);
    next_tx();
}

fn tournament_context(round: u8) -> u64 {
    paved::trial::context::pack(
        paved::trial::context::Context {
            kind: paved::trial::context::KIND_TOURNAMENT, period: TOURNAMENT_WEEK, sub: round,
        },
    )
}

/// `Trial` admits `who` to `game_id` of `round`; the gas of the call.
fn tournament_enter(
    tournament: ContractAddress, who: ContractAddress, round: u8, game_id: u32,
) -> u128 {
    let organiser = paved::ports::organiser::IOrganiserDispatcher { contract_address: tournament };
    let entry = paved::ports::organiser::pack_entry(tournament_context(round), game_id);
    start_cheat_caller_address(tournament, tournament_trial());
    let before = get_available_gas();
    organiser.enter(who, entry);
    let gas = before - get_available_gas();
    stop_cheat_caller_address(tournament);
    gas
}

/// `Trial` records `game_id` of `who`'s `round` with `score`; the gas of the call.
fn tournament_record(
    tournament: ContractAddress, who: ContractAddress, round: u8, game_id: u32, score: u32,
) -> u128 {
    let organiser = paved::ports::organiser::IOrganiserDispatcher { contract_address: tournament };
    let result = paved::ports::organiser::pack_result(
        tournament_context(round), game_id, score, tournament_day(round, 500),
    );
    start_cheat_caller_address(tournament, tournament_trial());
    let before = get_available_gas();
    organiser.record(who, result);
    let gas = before - get_available_gas();
    stop_cheat_caller_address(tournament);
    gas
}

/// The player of `seat` among the first `count` players.
fn tournament_at_seat(tournament: ContractAddress, count: u32, seat: u8) -> ContractAddress {
    let mut k = 0;
    loop {
        assert(k < count, 'Gas: no player in the seat');
        let (_, _, s, _) = tournament_of(tournament)
            .place_of(tournament_player(k), TOURNAMENT_WEEK);
        if s == seat {
            break tournament_player(k);
        }
        k += 1;
    }
}

/// A Wood of 33 drawn: seats 0 and 1 (turns 0 and 32) meet in round 1, their winner meets seat
/// 2's (turn 16) in round 2.
fn tournament_of_33() -> ContractAddress {
    let (tournament, standing) = tournament_world();
    tournament_register(tournament, standing, 0, 0, 33);
    tournament_draw(tournament);
    tournament
}

#[test]
fn test_gas_v1_tournament_register() {
    let (tournament, standing) = tournament_world();
    paved::mocks::standing::IStandingMockDispatcher { contract_address: standing }
        .set_league(tournament_player(0), 10);
    start_cheat_caller_address(tournament, tournament_player(0));
    let before = get_available_gas();
    tournament_of(tournament).register();
    let gas = before - get_available_gas();
    stop_cheat_caller_address(tournament);
    report("v1_tournament_register", gas, CEILING_TOURNAMENT_REGISTER);
}

#[test]
fn test_gas_v2_tournament_draw_nine_groups() {
    let (tournament, standing) = tournament_world();
    let mut group: u8 = 0;
    while group < 9 {
        let from: u32 = 16 * group.into();
        tournament_register(tournament, standing, group, from, from + 16);
        group += 1;
    }
    start_cheat_block_timestamp_global(tournament_day(1, 10));
    next_tx();
    let before = get_available_gas();
    tournament_of(tournament).draw(TOURNAMENT_WEEK);
    let gas = before - get_available_gas();
    report("v2_tournament_draw_nine_groups", gas, CEILING_TOURNAMENT_DRAW);
}

#[test]
fn test_gas_v3_tournament_enter_round_1() {
    let tournament = tournament_of_33();
    start_cheat_block_timestamp_global(tournament_day(1, 100));
    let who = tournament_at_seat(tournament, 33, 0);
    let gas = tournament_enter(tournament, who, 1, 1);
    report("v3_tournament_enter_round_1", gas, CEILING_TOURNAMENT_ENTER_FIRST);
}

#[test]
fn test_gas_v4_tournament_enter_round_2_resolving_round_1() {
    let tournament = tournament_of_33();
    let (a, b) = (tournament_at_seat(tournament, 33, 0), tournament_at_seat(tournament, 33, 1));
    start_cheat_block_timestamp_global(tournament_day(1, 100));
    tournament_enter(tournament, a, 1, 1);
    tournament_record(tournament, a, 1, 1, 500);
    tournament_enter(tournament, b, 1, 2);
    tournament_record(tournament, b, 1, 2, 400);
    start_cheat_block_timestamp_global(tournament_day(2, 100));
    let gas = tournament_enter(tournament, a, 2, 3);
    report("v4_tournament_enter_round_2", gas, CEILING_TOURNAMENT_ENTER_RESOLVE);
}

#[test]
fn test_gas_v5_tournament_record() {
    let tournament = tournament_of_33();
    let who = tournament_at_seat(tournament, 33, 0);
    start_cheat_block_timestamp_global(tournament_day(1, 100));
    tournament_enter(tournament, who, 1, 1);
    let gas = tournament_record(tournament, who, 1, 1, 500);
    report("v5_tournament_record", gas, CEILING_TOURNAMENT_RECORD);
}

/// v6. The loser of round 2 claims on the next Monday: round 2 resolved (two reads), one credit.
#[test]
fn test_gas_v6_tournament_claim() {
    let tournament = tournament_of_33();
    let (a, b) = (tournament_at_seat(tournament, 33, 0), tournament_at_seat(tournament, 33, 2));
    start_cheat_block_timestamp_global(tournament_day(1, 100));
    tournament_enter(tournament, a, 1, 1);
    start_cheat_block_timestamp_global(tournament_day(2, 100));
    tournament_enter(tournament, a, 2, 2);
    tournament_record(tournament, a, 2, 2, 100);
    tournament_enter(tournament, b, 2, 3);
    tournament_record(tournament, b, 2, 3, 200);
    start_cheat_block_timestamp_global(tournament_day(7, 100));
    start_cheat_caller_address(tournament, a);
    let before = get_available_gas();
    let cobbles = tournament_of(tournament).claim(TOURNAMENT_WEEK);
    let gas = before - get_available_gas();
    stop_cheat_caller_address(tournament);
    assert(cobbles == 10, 'Gas: round 2 reached');
    report("v6_tournament_claim", gas, CEILING_TOURNAMENT_CLAIM);
}

// C3 (#1195, `Guild`): one figure per entry point, the scenarios of `social.md` section 3.4. The
// level and the crowns are read from stand-ins (`LevelMock`, `StandingMock`), so a figure is the
// Guild's own plus its calls; the players are `SignerMock` accounts, so a signature check is one
// call and one ECDSA. Measured by CI's Test game job on the whole crate (test profile, snforge
// 0.64.0, run 47499940155, 2026-12-05); + 5 %, rounded up. The Guild's modules built alone measure
// 3 to 7 % less (`social.md` 11.5), so a ceiling is never set from that build.
// Measured 1,468,511 (CI, whole crate, test profile).
pub const CEILING_GUILD_CREATE_FIRST: u128 = 1541937;
// Measured 1,501,121 (CI, whole crate, test profile).
pub const CEILING_GUILD_CREATE_AGAIN: u128 = 1576178;
// Measured 622,802 (CI, whole crate, test profile).
pub const CEILING_GUILD_SETTINGS: u128 = 653943;
// Measured 1,177,752 (CI, whole crate, test profile).
pub const CEILING_GUILD_DISBAND: u128 = 1236640;
// Measured 795,542 (CI, whole crate, test profile).
pub const CEILING_GUILD_JOIN: u128 = 835320;
// Measured 1,314,262 (CI, whole crate, test profile).
pub const CEILING_GUILD_JOIN_REQUIREMENTS: u128 = 1379976;
// Measured 1,825,317 (CI, whole crate, test profile).
pub const CEILING_GUILD_ACCEPT_REQUEST: u128 = 1916583;
// Measured 1,396,826 (CI, whole crate, test profile).
pub const CEILING_GUILD_ACCEPT_INVITATION: u128 = 1466668;
// Measured 1,737,517 (CI, whole crate, test profile).
pub const CEILING_GUILD_ACCEPT_INVITATION_SWITCH: u128 = 1824393;
// Measured 2,205,927 (CI, whole crate, test profile).
pub const CEILING_GUILD_ACCEPT_INVITATION_DISBAND: u128 = 2316224;
// Measured 973,635 (CI, whole crate, test profile).
pub const CEILING_GUILD_KICK_OFFICER: u128 = 1022317;
// Measured 861,165 (CI, whole crate, test profile).
pub const CEILING_GUILD_KICK_LEADER: u128 = 904224;
// Measured 842,015 (CI, whole crate, test profile).
pub const CEILING_GUILD_PROMOTE: u128 = 884116;
// Measured 832,595 (CI, whole crate, test profile).
pub const CEILING_GUILD_DEMOTE: u128 = 874225;
// Measured 977,225 (CI, whole crate, test profile).
pub const CEILING_GUILD_MAKE_LEADER: u128 = 1026087;
// Measured 698,583 (CI, whole crate, test profile).
pub const CEILING_GUILD_LEAVE: u128 = 733513;
// Measured 544,513 (CI, whole crate, test profile).
pub const CEILING_GUILD_CHECK_IN: u128 = 571739;
// Measured 752,205 (CI, whole crate, test profile).
pub const CEILING_GUILD_CLAIM_ROTATION: u128 = 789816;
// Measured 878,601 (CI, whole crate, test profile).
pub const CEILING_GUILD_CONTEST_ROTATION: u128 = 922532;
// Measured 1,107,847 (CI, whole crate, test profile).
pub const CEILING_GUILD_FINISH_ROTATION: u128 = 1163240;
// Measured 384,952 (CI, whole crate, test profile).
pub const CEILING_GUILD_CANCEL_SIGNED: u128 = 404200;

const GUILD_T0: u64 = 1_800_000_000;
const GUILD_DAY: u64 = 86_400;

#[derive(Copy, Drop)]
struct GuildWorld {
    guild: ContractAddress,
    level: ContractAddress,
    standing: ContractAddress,
}

fn guild_deploy(name: ByteArray, calldata: Array<felt252>) -> ContractAddress {
    let declared = snforge_std::declare(name).unwrap();
    let class = snforge_std::DeclareResultTrait::contract_class(@declared);
    let (address, _) = snforge_std::ContractClassTrait::deploy(class, @calldata).unwrap();
    address
}

/// `Guild` wired to its stand-ins, at `GUILD_T0`.
fn guild_world() -> GuildWorld {
    start_cheat_block_timestamp_global(GUILD_T0);
    let level = guild_deploy("LevelMock", array![]);
    let standing = guild_deploy("StandingMock", array![]);
    let guild = guild_deploy("Guild", array![OWNER().into()]);
    let wiring = paved::systems::guild::IGuildWiringDispatcher { contract_address: guild };
    start_cheat_caller_address(guild, OWNER());
    paved::systems::guild::IGuildWiringDispatcherTrait::set_account(wiring, level);
    paved::systems::guild::IGuildWiringDispatcherTrait::set_matchmaker(wiring, standing);
    stop_cheat_caller_address(guild);
    GuildWorld { guild, level, standing }
}

fn guild_of(w: GuildWorld) -> paved::components::guild::IGuildDispatcher {
    paved::components::guild::IGuildDispatcher { contract_address: w.guild }
}

fn guild_secret(k: u32) -> felt252 {
    0x5eed0000 + k.into()
}

/// The `k`-th player: an account of their own key, at level 20 with 10,000 crowns.
fn guild_player(w: GuildWorld, k: u32) -> ContractAddress {
    let key = snforge_std::signature::stark_curve::StarkCurveKeyPairImpl::from_secret_key(
        guild_secret(k),
    );
    let declared = snforge_std::declare("SignerMock").unwrap();
    let class = snforge_std::DeclareResultTrait::contract_class(@declared);
    let at: ContractAddress = (0x7e55 + k.into()).try_into().unwrap();
    let (address, _) = snforge_std::ContractClassTrait::deploy_at(
        class, @array![key.public_key], at,
    )
        .unwrap();
    paved::mocks::level::ILevelMockDispatcherTrait::set_level(
        paved::mocks::level::ILevelMockDispatcher { contract_address: w.level }, address.into(), 20,
    );
    paved::mocks::standing::IStandingMockDispatcherTrait::set_crowns(
        paved::mocks::standing::IStandingMockDispatcher { contract_address: w.standing },
        address,
        10_000,
    );
    address
}

fn guild_sign(k: u32, signer: ContractAddress, struct_hash: felt252) -> Array<felt252> {
    let key = snforge_std::signature::stark_curve::StarkCurveKeyPairImpl::from_secret_key(
        guild_secret(k),
    );
    let hash = paved::components::signed::message_hash(
        paved::guild::messages::DOMAIN,
        starknet::get_tx_info().unbox().chain_id,
        signer,
        struct_hash,
    );
    let (r, s) = snforge_std::signature::stark_curve::StarkCurveSignerImpl::sign(key, hash)
        .unwrap();
    array![r, s]
}

fn guild_as(w: GuildWorld, who: ContractAddress) {
    start_cheat_caller_address(w.guild, who);
}

/// `leader` creates an Open guild named `name`, no requirement.
fn guild_found(w: GuildWorld, leader: ContractAddress, name: felt252) -> u32 {
    guild_as(w, leader);
    guild_of(w).create(name, 0x08000000, 1, 0, 0)
}

fn guild_enter(w: GuildWorld, who: ContractAddress, guild_id: u32) {
    guild_as(w, who);
    guild_of(w).join(guild_id);
}

/// A guild of a leader (1), an Officer (2), a Veteran (3) and Recruits (4, 5).
fn guild_ranked(w: GuildWorld) -> u32 {
    let id = guild_found(w, guild_player(w, 1), 'Iron Quay');
    for k in 2..6_u32 {
        guild_enter(w, guild_player(w, k), id);
    }
    let leader = guild_player_at(1);
    guild_as(w, leader);
    for _ in 0..3_u8 {
        guild_of(w).promote(guild_player_at(2));
    }
    for _ in 0..2_u8 {
        guild_of(w).promote(guild_player_at(3));
    }
    id
}

/// The address of the `k`-th player, once deployed.
fn guild_player_at(k: u32) -> ContractAddress {
    (0x7e55 + k.into()).try_into().unwrap()
}

fn guild_invitation(
    w: GuildWorld, k: u32, inviter: ContractAddress, invitee: ContractAddress, guild_id: u32,
) -> (paved::guild::messages::Invitation, Array<felt252>) {
    let nonce = guild_of(w).membership(invitee).nonce;
    let i = paved::guild::messages::Invitation {
        guild_id, inviter, invitee, nonce, expiry: GUILD_T0 + 7 * GUILD_DAY,
    };
    let signature = guild_sign(k, inviter, paved::guild::messages::invitation_hash(w.guild, @i));
    (i, signature)
}

/// A player's first guild ever: the guild, the name and the member slots new, the count rewritten;
/// the level read (one call).
#[test]
fn test_gas_guild_create_first() {
    let w = guild_world();
    let leader = guild_player(w, 1);
    guild_as(w, leader);
    let before = get_available_gas();
    guild_of(w).create('Iron Quay', 0x08010203, 2, 5, 300);
    let gas = before - get_available_gas();
    report("guild_create_first", gas, CEILING_GUILD_CREATE_FIRST);
}

/// A player who led a guild before and disbanded it creates another, a day later.
#[test]
fn test_gas_guild_create_again() {
    let w = guild_world();
    let leader = guild_player(w, 1);
    guild_found(w, leader, 'Iron Quay');
    guild_of(w).disband('Iron Quay');
    start_cheat_block_timestamp_global(GUILD_T0 + GUILD_DAY);
    let before = get_available_gas();
    guild_of(w).create('Stone Ward', 0x08010203, 2, 5, 300);
    let gas = before - get_available_gas();
    report("guild_create_again", gas, CEILING_GUILD_CREATE_AGAIN);
}

#[test]
fn test_gas_guild_update_settings() {
    let w = guild_world();
    guild_found(w, guild_player(w, 1), 'Iron Quay');
    let before = get_available_gas();
    guild_of(w).update_settings(0x08010203, 2, 5, 300);
    let gas = before - get_available_gas();
    report("guild_update_settings", gas, CEILING_GUILD_SETTINGS);
}

/// The leader alone disbands: the name and the guild freed, their slot rewritten.
#[test]
fn test_gas_guild_disband() {
    let w = guild_world();
    guild_found(w, guild_player(w, 1), 'Iron Quay');
    let before = get_available_gas();
    guild_of(w).disband('Iron Quay');
    let gas = before - get_available_gas();
    report("guild_disband", gas, CEILING_GUILD_DISBAND);
}

/// An Open guild with no requirement, a player whose slot exists (they left a guild before).
#[test]
fn test_gas_guild_join() {
    let w = guild_world();
    let id = guild_found(w, guild_player(w, 1), 'Iron Quay');
    let a = guild_player(w, 2);
    guild_as(w, a);
    guild_of(w).cancel_signed();
    let before = get_available_gas();
    guild_of(w).join(id);
    let gas = before - get_available_gas();
    report("guild_join", gas, CEILING_GUILD_JOIN);
}

/// An Open guild asking a level and crowns: two calls.
#[test]
fn test_gas_guild_join_requirements() {
    let w = guild_world();
    let id = guild_found(w, guild_player(w, 1), 'Iron Quay');
    guild_of(w).update_settings(0x08000000, 1, 5, 300);
    let a = guild_player(w, 2);
    guild_as(w, a);
    guild_of(w).cancel_signed();
    let before = get_available_gas();
    guild_of(w).join(id);
    let gas = before - get_available_gas();
    report("guild_join_requirements", gas, CEILING_GUILD_JOIN_REQUIREMENTS);
}

/// A Veteran accepts a request to a By-request guild with requirements: the signature checked (one
/// call), the level and the crowns read (two calls).
#[test]
fn test_gas_guild_accept_request() {
    let w = guild_world();
    let id = guild_ranked(w);
    guild_as(w, guild_player_at(1));
    guild_of(w).update_settings(0x08000000, 2, 5, 300);
    let applicant = guild_player(w, 6);
    guild_as(w, applicant);
    guild_of(w).cancel_signed();
    let r = paved::guild::messages::JoinRequest {
        guild_id: id, player: applicant, nonce: 1, expiry: GUILD_T0 + 7 * GUILD_DAY,
    };
    let signature = guild_sign(6, applicant, paved::guild::messages::request_hash(w.guild, @r));
    guild_as(w, guild_player_at(3));
    let before = get_available_gas();
    guild_of(w).accept_request(r, signature.span());
    let gas = before - get_available_gas();
    report("guild_accept_request", gas, CEILING_GUILD_ACCEPT_REQUEST);
}

/// A guildless invitee accepts a Member's invitation.
#[test]
fn test_gas_guild_accept_invitation() {
    let w = guild_world();
    let id = guild_ranked(w);
    let invitee = guild_player(w, 6);
    guild_as(w, invitee);
    guild_of(w).cancel_signed();
    let (i, signature) = guild_invitation(w, 3, guild_player_at(3), invitee, id);
    guild_as(w, invitee);
    let before = get_available_gas();
    guild_of(w).accept_invitation(i, signature.span(), 0);
    let gas = before - get_available_gas();
    report("guild_accept_invitation", gas, CEILING_GUILD_ACCEPT_INVITATION);
}

/// The invitee leaves another guild in the same call.
#[test]
fn test_gas_guild_accept_invitation_switch() {
    let w = guild_world();
    let id = guild_ranked(w);
    start_cheat_block_timestamp_global(GUILD_T0 + 1);
    let other = guild_found(w, guild_player(w, 6), 'Stone Ward');
    let invitee = guild_player(w, 7);
    guild_enter(w, invitee, other);
    let (i, signature) = guild_invitation(w, 3, guild_player_at(3), invitee, id);
    guild_as(w, invitee);
    let before = get_available_gas();
    guild_of(w).accept_invitation(i, signature.span(), 0);
    let gas = before - get_available_gas();
    report("guild_accept_invitation_switch", gas, CEILING_GUILD_ACCEPT_INVITATION_SWITCH);
}

/// The invitee leads a guild alone and disbands it in the same call.
#[test]
fn test_gas_guild_accept_invitation_disband() {
    let w = guild_world();
    let id = guild_ranked(w);
    start_cheat_block_timestamp_global(GUILD_T0 + 1);
    let invitee = guild_player(w, 6);
    guild_found(w, invitee, 'Stone Ward');
    let (i, signature) = guild_invitation(w, 3, guild_player_at(3), invitee, id);
    guild_as(w, invitee);
    let before = get_available_gas();
    guild_of(w).accept_invitation(i, signature.span(), 'Stone Ward');
    let gas = before - get_available_gas();
    report("guild_accept_invitation_disband", gas, CEILING_GUILD_ACCEPT_INVITATION_DISBAND);
}

/// An Officer kicks a Recruit: their kick time written.
#[test]
fn test_gas_guild_kick_by_officer() {
    let w = guild_world();
    guild_ranked(w);
    guild_as(w, guild_player_at(2));
    let before = get_available_gas();
    guild_of(w).kick(guild_player_at(4));
    let gas = before - get_available_gas();
    report("guild_kick_officer", gas, CEILING_GUILD_KICK_OFFICER);
}

/// The leader kicks: no kick time.
#[test]
fn test_gas_guild_kick_by_leader() {
    let w = guild_world();
    guild_ranked(w);
    guild_as(w, guild_player_at(1));
    let before = get_available_gas();
    guild_of(w).kick(guild_player_at(4));
    let gas = before - get_available_gas();
    report("guild_kick_leader", gas, CEILING_GUILD_KICK_LEADER);
}

/// An Officer promotes a Recruit.
#[test]
fn test_gas_guild_promote() {
    let w = guild_world();
    guild_ranked(w);
    guild_as(w, guild_player_at(2));
    let before = get_available_gas();
    guild_of(w).promote(guild_player_at(4));
    let gas = before - get_available_gas();
    report("guild_promote", gas, CEILING_GUILD_PROMOTE);
}

/// An Officer demotes a Veteran.
#[test]
fn test_gas_guild_demote() {
    let w = guild_world();
    guild_ranked(w);
    guild_as(w, guild_player_at(2));
    let before = get_available_gas();
    guild_of(w).demote(guild_player_at(3));
    let gas = before - get_available_gas();
    report("guild_demote", gas, CEILING_GUILD_DEMOTE);
}

#[test]
fn test_gas_guild_make_leader() {
    let w = guild_world();
    guild_ranked(w);
    guild_as(w, guild_player_at(1));
    let before = get_available_gas();
    guild_of(w).make_leader(guild_player_at(2));
    let gas = before - get_available_gas();
    report("guild_make_leader", gas, CEILING_GUILD_MAKE_LEADER);
}

#[test]
fn test_gas_guild_leave() {
    let w = guild_world();
    guild_ranked(w);
    guild_as(w, guild_player_at(4));
    let before = get_available_gas();
    guild_of(w).leave();
    let gas = before - get_available_gas();
    report("guild_leave", gas, CEILING_GUILD_LEAVE);
}

/// The leader's check-in of a new day.
#[test]
fn test_gas_guild_check_in() {
    let w = guild_world();
    guild_ranked(w);
    start_cheat_block_timestamp_global(GUILD_T0 + GUILD_DAY);
    guild_as(w, guild_player_at(1));
    let before = get_available_gas();
    guild_of(w).check_in();
    let gas = before - get_available_gas();
    report("guild_check_in", gas, CEILING_GUILD_CHECK_IN);
}

/// A Recruit claims the rotation for the Officer, the first claim of the guild (its heir slot new).
#[test]
fn test_gas_guild_claim_rotation() {
    let w = guild_world();
    let id = guild_ranked(w);
    start_cheat_block_timestamp_global(GUILD_T0 + 35 * GUILD_DAY);
    guild_as(w, guild_player_at(4));
    let before = get_available_gas();
    guild_of(w).claim_rotation(id, guild_player_at(2));
    let gas = before - get_available_gas();
    report("guild_claim_rotation", gas, CEILING_GUILD_CLAIM_ROTATION);
}

/// The Officer who joined first replaces a later-joined Officer as the heir.
#[test]
fn test_gas_guild_contest_rotation() {
    let w = guild_world();
    let id = guild_ranked(w);
    start_cheat_block_timestamp_global(GUILD_T0 + 10);
    let late = guild_player(w, 6);
    guild_enter(w, late, id);
    guild_as(w, guild_player_at(1));
    for _ in 0..3_u8 {
        guild_of(w).promote(late);
    }
    start_cheat_block_timestamp_global(GUILD_T0 + 35 * GUILD_DAY);
    guild_as(w, guild_player_at(4));
    guild_of(w).claim_rotation(id, late);
    let before = get_available_gas();
    guild_of(w).contest_rotation(id, guild_player_at(2));
    let gas = before - get_available_gas();
    report("guild_contest_rotation", gas, CEILING_GUILD_CONTEST_ROTATION);
}

#[test]
fn test_gas_guild_finish_rotation() {
    let w = guild_world();
    let id = guild_ranked(w);
    start_cheat_block_timestamp_global(GUILD_T0 + 35 * GUILD_DAY);
    guild_as(w, guild_player_at(4));
    guild_of(w).claim_rotation(id, guild_player_at(2));
    start_cheat_block_timestamp_global(GUILD_T0 + 36 * GUILD_DAY);
    let before = get_available_gas();
    let done = guild_of(w).finish_rotation(id, guild_player_at(1));
    let gas = before - get_available_gas();
    assert(done, 'Gas: rotation finished');
    report("guild_finish_rotation", gas, CEILING_GUILD_FINISH_ROTATION);
}

#[test]
fn test_gas_guild_cancel_signed() {
    let w = guild_world();
    guild_ranked(w);
    guild_as(w, guild_player_at(4));
    let before = get_available_gas();
    guild_of(w).cancel_signed();
    let gas = before - get_available_gas();
    report("guild_cancel_signed", gas, CEILING_GUILD_CANCEL_SIGNED);
}

// C4 (#1196, the Joust in `Guild`): j1 a registration (the rank read locally, the band's first:
// its counter, the week's bands, the registration), j2 the pairing of a week whose 32 bands each
// hold 3 guilds (the bound: 32 counters, 32 shuffles and inverses, a carry out of every band, 32
// draws written), j3 a member's first game (`Organiser.enter`: the guild's week and the member's
// written), j4 the end of the game that enters a full top ten (`Organiser.record`: the 10th moved
// to the 11th), j5 the settlement of a pair (both results, both ratings), j6 a claim (one credit).
// The pairing's word is a stand-in's (`FixedVrfProvider`), the credit a stand-in's (`PurseMock`):
// a figure is the Joust's own and one call. Measured on the Joust's modules built alone with this
// file's Joust tests (test profile, snforge 0.64.0, 2026-12-05; the whole crate's test build does
// not fit the build machine's memory rule): j1 1,396,781, j2 18,787,571, j3 1,169,478, j4
// 2,638,770, j5 1,858,290, j6 903,000; + 5 %, rounded up.
pub const CEILING_JOUST_REGISTER: u128 = 1466621;
pub const CEILING_JOUST_PAIR_32_BANDS: u128 = 19719632;
pub const CEILING_JOUST_ENTER_FIRST: u128 = 1227952;
pub const CEILING_JOUST_RECORD_FULL_TOP: u128 = 2770709;
pub const CEILING_JOUST_SETTLE_PAIR: u128 = 1951205;
pub const CEILING_JOUST_CLAIM: u128 = 948150;

/// The Joust's week in the gas tests (the default calendar).
const JOUST_WEEK: u32 = 3_000;

fn joust_day(week: u32, day: u8, second: u64) -> u64 {
    paved::schedule::clock::FIRST_MONDAY_S
        + week.into() * paved::schedule::clock::WEEK_S.into()
        + day.into() * paved::schedule::clock::DAY_S
        + second
}

fn joust_member(g: u32, k: u32) -> ContractAddress {
    ('JOUSTER' + (g * 100 + k).into()).try_into().unwrap()
}

fn joust_trial() -> ContractAddress {
    'TRIAL'.try_into().unwrap()
}

fn joust_of(guild: ContractAddress) -> paved::components::joust::IJoustDispatcher {
    paved::components::joust::IJoustDispatcher { contract_address: guild }
}

/// `Guild` with `guilds` guilds of `members` each (guild `g` led by its member 0), its levels from
/// a stand-in, its Cobbles on another, its pairings' word fixed, `TRIAL` its `Trial`; Monday of
/// the Joust's week.
fn joust_world(guilds: u32, members: u32) -> ContractAddress {
    start_cheat_block_timestamp_global(joust_day(JOUST_WEEK, 0, 100));
    let level = guild_deploy("LevelMock", array![]);
    let standing = guild_deploy("StandingMock", array![]);
    let purse = guild_deploy("PurseMock", array![]);
    let vrf = guild_deploy("FixedVrfProvider", array!['WORD']);
    let guild = guild_deploy("Guild", array![OWNER().into()]);
    let wiring = paved::systems::guild::IGuildWiringDispatcher { contract_address: guild };
    start_cheat_caller_address(guild, OWNER());
    paved::systems::guild::IGuildWiringDispatcherTrait::set_account(wiring, level);
    paved::systems::guild::IGuildWiringDispatcherTrait::set_matchmaker(wiring, standing);
    paved::systems::guild::IGuildWiringDispatcherTrait::set_trial(wiring, joust_trial());
    paved::systems::guild::IGuildWiringDispatcherTrait::set_vrf_provider(wiring, vrf);
    let names = array!['Alpha', 'Bravo'];
    let mut g = 0;
    while g < guilds {
        let leader = joust_member(g, 0);
        paved::mocks::level::ILevelMockDispatcherTrait::set_level(
            paved::mocks::level::ILevelMockDispatcher { contract_address: level }, leader.into(), 2,
        );
        start_cheat_caller_address(guild, leader);
        let id = paved::components::guild::IGuildDispatcher { contract_address: guild }
            .create(*names.at(g), 0x08000000, 1, 0, 0);
        let mut k = 1;
        while k < members {
            start_cheat_caller_address(guild, joust_member(g, k));
            paved::components::guild::IGuildDispatcher { contract_address: guild }.join(id);
            k += 1;
        }
        g += 1;
    }
    start_cheat_caller_address(guild, OWNER());
    paved::systems::guild::IGuildWiringDispatcherTrait::set_account(wiring, purse);
    stop_cheat_caller_address(guild);
    guild
}

/// Each guild registered by its leader, then the week paired on Friday.
fn joust_paired(guild: ContractAddress, guilds: u32) {
    let mut g = 0;
    while g < guilds {
        start_cheat_caller_address(guild, joust_member(g, 0));
        joust_of(guild).register(g + 1);
        g += 1;
    }
    stop_cheat_caller_address(guild);
    start_cheat_block_timestamp_global(joust_day(JOUST_WEEK, 4, 100));
    next_tx();
    joust_of(guild).pair(JOUST_WEEK);
    next_tx();
}

fn joust_context() -> u64 {
    paved::trial::context::pack(
        paved::trial::context::Context {
            kind: paved::trial::context::KIND_JOUST, period: JOUST_WEEK, sub: 4,
        },
    )
}

fn joust_organiser(guild: ContractAddress) -> paved::ports::organiser::IOrganiserDispatcher {
    paved::ports::organiser::IOrganiserDispatcher { contract_address: guild }
}

/// `Trial` enters `who`'s game `game_id`, on Friday. Returns the gas.
fn joust_enter(guild: ContractAddress, who: ContractAddress, game_id: u32) -> u128 {
    start_cheat_caller_address(guild, joust_trial());
    let entry = paved::ports::organiser::pack_entry(joust_context(), game_id);
    let before = get_available_gas();
    joust_organiser(guild).enter(who, entry);
    let gas = before - get_available_gas();
    stop_cheat_caller_address(guild);
    gas
}

/// `Trial` records `who`'s game `game_id` with `score`. Returns the gas.
fn joust_record(guild: ContractAddress, who: ContractAddress, game_id: u32, score: u32) -> u128 {
    start_cheat_caller_address(guild, joust_trial());
    let result = paved::ports::organiser::pack_result(joust_context(), game_id, score, 0);
    let before = get_available_gas();
    joust_organiser(guild).record(who, result);
    let gas = before - get_available_gas();
    stop_cheat_caller_address(guild);
    gas
}

#[test]
fn test_gas_j1_joust_register() {
    let guild = joust_world(1, 1);
    start_cheat_caller_address(guild, joust_member(0, 0));
    let before = get_available_gas();
    joust_of(guild).register(1);
    let gas = before - get_available_gas();
    stop_cheat_caller_address(guild);
    report("j1_joust_register", gas, CEILING_JOUST_REGISTER);
}

/// j2. The bound of a pairing: every band holds 3 guilds (written in storage: 96 guilds would need
/// ratings in every band), so each band shuffles and carries one down.
#[test]
fn test_gas_j2_joust_pair_32_bands() {
    let guild = joust_world(0, 0);
    let week = paved::joust::packing::Week { bands: 0xffffffff, ..Default::default() };
    store_felts(
        guild,
        map_entry_address(selector!("joust_weeks"), array![JOUST_WEEK.into()].span()),
        array![paved::joust::packing::WeekPacking::pack(week)].span(),
    );
    let mut band: u8 = 0;
    while band < 32 {
        let key = paved::joust::packing::band_key(JOUST_WEEK, band);
        store_felts(
            guild,
            map_entry_address(selector!("joust_counts"), array![key.into()].span()),
            array![3].span(),
        );
        band += 1;
    }
    start_cheat_block_timestamp_global(joust_day(JOUST_WEEK, 4, 100));
    next_tx();
    let before = get_available_gas();
    joust_of(guild).pair(JOUST_WEEK);
    let gas = before - get_available_gas();
    let draw = joust_of(guild).band_draw(JOUST_WEEK, 0);
    assert(draw.players == 3 && draw.carried && !draw.down, 'Gas: the last band');
    report("j2_joust_pair_32_bands", gas, CEILING_JOUST_PAIR_32_BANDS);
}

#[test]
fn test_gas_j3_joust_enter_first_game() {
    let guild = joust_world(1, 2);
    joust_paired(guild, 1);
    let gas = joust_enter(guild, joust_member(0, 1), 1);
    report("j3_joust_enter_first", gas, CEILING_JOUST_ENTER_FIRST);
}

/// j4. The 11th member's game ends above the full top ten's 10th: it takes its place.
#[test]
fn test_gas_j4_joust_record_into_a_full_top_ten() {
    let guild = joust_world(1, 11);
    joust_paired(guild, 1);
    let mut k = 0;
    while k < 10 {
        joust_enter(guild, joust_member(0, k), k + 1);
        joust_record(guild, joust_member(0, k), k + 1, 100 + 10 * k);
        k += 1;
    }
    joust_enter(guild, joust_member(0, 10), 11);
    let gas = joust_record(guild, joust_member(0, 10), 11, 150);
    let team = joust_of(guild).team(JOUST_WEEK, 1);
    assert(team.played == 11 && team.eleventh == 100, 'Gas: the 11th');
    report("j4_joust_record_full_top", gas, CEILING_JOUST_RECORD_FULL_TOP);
}

#[test]
fn test_gas_j5_joust_settle_a_pair() {
    let guild = joust_world(2, 2);
    joust_paired(guild, 2);
    joust_enter(guild, joust_member(0, 1), 1);
    joust_record(guild, joust_member(0, 1), 1, 300);
    joust_enter(guild, joust_member(1, 1), 2);
    joust_record(guild, joust_member(1, 1), 2, 200);
    start_cheat_block_timestamp_global(joust_day(JOUST_WEEK + 1, 0, 100));
    let before = get_available_gas();
    let outcome = joust_of(guild).settle(JOUST_WEEK, 1);
    let gas = before - get_available_gas();
    assert(outcome == paved::joust::rules::WIN, 'Gas: a win');
    report("j5_joust_settle_pair", gas, CEILING_JOUST_SETTLE_PAIR);
}

#[test]
fn test_gas_j6_joust_claim() {
    let guild = joust_world(2, 2);
    joust_paired(guild, 2);
    joust_enter(guild, joust_member(0, 1), 1);
    joust_record(guild, joust_member(0, 1), 1, 300);
    start_cheat_block_timestamp_global(joust_day(JOUST_WEEK + 1, 0, 100));
    joust_of(guild).settle(JOUST_WEEK, 1);
    start_cheat_caller_address(guild, joust_member(0, 1));
    let before = get_available_gas();
    let cobbles = joust_of(guild).claim(JOUST_WEEK);
    let gas = before - get_available_gas();
    stop_cheat_caller_address(guild);
    assert(cobbles == 50, 'Gas: a win');
    report("j6_joust_claim", gas, CEILING_JOUST_CLAIM);
}

// C7 (#1199, `Colossus`): cl1 the week's open (the VRF word, the size), cl2 and cl3 a district's
// and the heart's raise (the start drawn, its closed structures walked), cl4 the fixture's first
// tile closing and sealing nothing, cl5 the fixture's tile setting the most stones on a district,
// cl6 the fixture's tile that seals (three holes at once, then the holes around them searched
// again), cl7 the worst closing: the heart one forest of 255 tiles closed by its last hole, cl8 a
// claim (four tiers, one call to `Account`); cl9 and cl10 a round of a seal's search
// (`GridTrait::dead_near`, every hole within 3 steps of a cell) at the middle of a district's and
// of the heart's start (36 and 144 holes, the most a board has). cl4 to cl6 and cl8 start from the
// fixture's checkpoint before their tile.
// Measured on the Colossus's modules built alone with these tests (test profile, snforge 0.64.0;
// the whole crate's test build does not fit the build machine's memory rule, 2026-12-07): cl1
// 1,241,073, cl2 46,447,876, cl3 174,250,282, cl4 26,464,869, cl5 21,291,770, cl6 57,741,576, cl7
// 157,813,854, cl8 1,259,058, cl9 13,970,364, cl10 13,946,667 (`docs/architecture/colossus.md`,
// "Measures", with the release figures); + 5 %, rounded up.
use paved::colossus::draw::draw_board;
use paved::colossus::grid::{GridTrait, code_of};
use paved::colossus::packing::{
    Board as ColossusBoardState, BoardPacking as ColossusBoardPacking,
    Builder as ColossusBuilderState, BuilderPacking as ColossusBuilderPacking, Site as ColossusSite,
    SitePacking as ColossusSitePacking, score_word,
};
use paved::colossus::rules::hand_plan;
use paved::systems::colossus::{IColossusAdminDispatcherTrait, IColossusDispatcherTrait};

pub const CEILING_CL_OPEN: u128 = 1303127;
pub const CEILING_CL_RAISE: u128 = 48770270;
pub const CEILING_CL_RAISE_HEART: u128 = 182962797;
pub const CEILING_CL_PLACE: u128 = 27788113;
pub const CEILING_CL_PLACE_STONES: u128 = 22356359;
pub const CEILING_CL_PLACE_SEAL: u128 = 60628655;
pub const CEILING_CL_PLACE_FOREST: u128 = 165704547;
pub const CEILING_CL_CLAIM: u128 = 1322011;
pub const CEILING_CL_DEAD_DISTRICT: u128 = 14668883;
pub const CEILING_CL_DEAD_HEART: u128 = 14644001;

/// The Colossus's week of the gas tests (a winter: the city), the fixture's.
const CL_WEEK: u32 = 2_980;

fn cl_start() -> u64 {
    paved::schedule::clock::FIRST_MONDAY_S + CL_WEEK.into() * paved::schedule::clock::WEEK_S.into()
}

fn cl_seed() -> felt252 {
    core::poseidon::poseidon_hash_span(array![CL_WEEK.into(), 'COLOSSUS'].span())
}

fn cl_of(colossus: ContractAddress) -> paved::systems::colossus::IColossusDispatcher {
    paved::systems::colossus::IColossusDispatcher { contract_address: colossus }
}

/// `Colossus` and a VRF provider of the fixture's word, its `Account` set (a reporter of it), at
/// the week's start.
fn cl_world() -> (ContractAddress, ContractAddress) {
    start_cheat_block_timestamp_global(cl_start() + 100);
    let account = mp_deploy("Account", array![OWNER().into()]);
    let colossus = mp_deploy("Colossus", array![OWNER().into()]);
    let vrf = mp_deploy("FixedVrfProvider", array![cl_seed()]);
    start_cheat_caller_address(colossus, OWNER());
    let admin = paved::systems::colossus::IColossusAdminDispatcher { contract_address: colossus };
    admin.set_vrf_provider(vrf);
    admin.set_account(account);
    stop_cheat_caller_address(colossus);
    start_cheat_caller_address(account, OWNER());
    IAccountDispatcher { contract_address: account }.set_reporter(colossus, true);
    stop_cheat_caller_address(account);
    (colossus, account)
}

fn cl_open(colossus: ContractAddress) -> u128 {
    start_cheat_transaction_hash_global('CL_OPEN');
    let before = get_available_gas();
    cl_of(colossus).open(CL_WEEK);
    let gas = before - get_available_gas();
    start_cheat_transaction_hash_global('CL_AFTER');
    gas
}

fn cl_place(
    colossus: ContractAddress, who: ContractAddress, board: u32, card: u8, o: u8, x: u32, y: u32,
) -> (u128, u32) {
    start_cheat_caller_address(colossus, who);
    let before = get_available_gas();
    let stones = cl_of(colossus).place(board, card, o, x, y);
    let gas = before - get_available_gas();
    stop_cheat_caller_address(colossus);
    (gas, stones)
}

#[derive(Drop, Serde)]
struct ColossusGasFixture {
    attempts: Array<u64>,
    checkpoints: Array<u64>,
    claims: Array<u32>,
    ends: Array<u32>,
    starts: Array<u32>,
    top: Array<u64>,
    version: u32,
    week: u32,
}

fn cl_fixture() -> ColossusGasFixture {
    FileParser::<ColossusGasFixture>::parse_json(@FileTrait::new("fixtures/colossus.json")).unwrap()
}

fn cl_builder(index: u64) -> ContractAddress {
    let felt: felt252 = (0x1000 + index).into();
    felt.try_into().unwrap()
}

/// The words of a checkpoint of the fixture (`paved::tests::colossus`, `load_checkpoint`).
const CL_CHECKPOINT_WORDS: u32 = 4 + 171 + 30 * 4 + 10 * 3;

fn cl_store(colossus: ContractAddress, name: felt252, keys: Array<felt252>, value: felt252) {
    store_felts(colossus, map_entry_address(name, keys.span()), array![value].span());
}

/// The fixture's state at its last checkpoint before word `until`, written in storage for board
/// `board` (the site, that board's cells and counters, the builders, the top ten); then the
/// board's tiles laid from the checkpoint, laid again, and the attempt at `until`: its gas, its
/// stones checked against the fixture's.
fn cl_replay(
    colossus: ContractAddress, fixture: @ColossusGasFixture, board: u32, until: u32,
) -> u128 {
    let attempts = fixture.attempts.span();
    let checkpoints = fixture.checkpoints.span();
    let mut c: u32 = 0;
    while c
        + CL_CHECKPOINT_WORDS < checkpoints.len()
            && *checkpoints.at(c + CL_CHECKPOINT_WORDS) <= until.into() {
        c += CL_CHECKPOINT_WORDS;
    }
    let checkpoint = checkpoints.slice(c, CL_CHECKPOINT_WORDS);
    let word = |at: u32| -> u64 {
        *checkpoint.at(at)
    };
    // [Setup] The site and the board
    let site = ColossusSite {
        opened: true,
        rings: 1,
        stones: word(1).try_into().unwrap(),
        builders: word(2).try_into().unwrap(),
        tiers: word(3).try_into().unwrap(),
        raised: 13,
    };
    cl_store(
        colossus, selector!("col_sites"), array![CL_WEEK.into()], ColossusSitePacking::pack(site),
    );
    let size: u32 = if board == 0 {
        16
    } else {
        8
    };
    let first: u32 = if board == 0 {
        0
    } else {
        256 + (board - 1) * 64
    };
    // [Setup] The board's cells, six a word in the checkpoint
    let mut cells: Array<u8> = array![];
    let mut w = first / 6;
    while w * 6 < first + size * size {
        let mut packed = word(4 + w);
        let mut j: u32 = 0;
        while j < 6 {
            cells.append((packed % 0x100).try_into().unwrap());
            packed = packed / 0x100;
            j += 1;
        }
        w += 1;
    }
    let skip = first % 6;
    let mut grid = GridTrait::new(size);
    let mut holes: u16 = 0;
    let mut stones: u16 = 0;
    let mut cell: u32 = 0;
    while cell < size * size {
        let code = *cells.at(skip + cell);
        grid.set(cell, code);
        if code == 0 {
            holes += 1;
        }
        if code & 0x80 != 0 {
            stones += 1;
        }
        cell += 1;
    }
    let mut i: u32 = 0;
    for felt in grid.felts() {
        cl_store(
            colossus, selector!("col_cells"), array![CL_WEEK.into(), board.into(), i.into()], felt,
        );
        i += 1;
    }
    let state = ColossusBoardState { raised: true, holes, stones };
    cl_store(
        colossus,
        selector!("col_boards"),
        array![CL_WEEK.into(), board.into()],
        ColossusBoardPacking::pack(state),
    );
    // [Setup] The top ten and the builders
    let top = 4 + 171 + 30 * 4;
    let mut in_top: Array<u64> = array![];
    let mut place: u32 = 0;
    while place < 10 {
        let who = word(top + 3 * place);
        if who != 255 {
            in_top.append(who);
            let keys = array![CL_WEEK.into(), place.into()];
            cl_store(colossus, selector!("col_top_players"), keys.clone(), cl_builder(who).into());
            let score = score_word(
                word(top + 3 * place + 1).try_into().unwrap(),
                cl_start() + word(top + 3 * place + 2),
            );
            cl_store(colossus, selector!("col_top_scores"), keys, score);
        }
        place += 1;
    }
    let mut b: u64 = 0;
    while b < 30 {
        let at = 4 + 171 + 4 * b.try_into().unwrap();
        let stones: u32 = word(at + 2).try_into().unwrap();
        let tiles: u16 = word(at + 1).try_into().unwrap();
        let mut listed = false;
        for who in in_top.span() {
            if *who == b {
                listed = true;
            }
        }
        let state = ColossusBuilderState {
            used: word(at).try_into().unwrap(),
            tiles,
            stones,
            at: if tiles == 0 {
                0
            } else {
                cl_start() + word(at + 3)
            },
            claimed: 0,
            top_claimed: false,
            in_top: listed,
        };
        cl_store(
            colossus,
            selector!("col_builders"),
            array![cl_builder(b).into(), CL_WEEK.into()],
            ColossusBuilderPacking::pack(state),
        );
        b += 1;
    }
    // [Effect] The board's tiles from the checkpoint, then the attempt measured
    let mut i: u32 = word(0).try_into().unwrap();
    let mut gas = 0;
    while i <= until {
        let k: u32 = (*attempts.at(i + 10)).try_into().unwrap();
        let on: u32 = (*attempts.at(i + 3)).try_into().unwrap();
        if on == board && *attempts.at(i + 7) == 0 {
            start_cheat_block_timestamp_global(cl_start() + *attempts.at(i));
            let (spent, stones) = cl_place(
                colossus,
                cl_builder(*attempts.at(i + 1)),
                board,
                (*attempts.at(i + 2)).try_into().unwrap(),
                (*attempts.at(i + 4)).try_into().unwrap(),
                (*attempts.at(i + 5)).try_into().unwrap(),
                (*attempts.at(i + 6)).try_into().unwrap(),
            );
            assert(stones.into() == *attempts.at(i + 8), 'Gas: the fixture\'s stones');
            gas = spent;
        }
        i += 11 + k;
    }
    gas
}

/// The word index of the fixture's attempt on a district chosen by `pick`: 0 the first tile laid
/// that sets no stone and seals nothing, 1 the tile setting the most stones, 2 the first that
/// seals.
fn cl_find(fixture: @ColossusGasFixture, pick: u8) -> (u32, u32) {
    let attempts = fixture.attempts.span();
    let mut i: u32 = 0;
    let mut best: u64 = 0;
    let mut found: (u32, u32) = (0, 0);
    while i < attempts.len() {
        let k = *attempts.at(i + 10);
        let board: u32 = (*attempts.at(i + 3)).try_into().unwrap();
        let laid = *attempts.at(i + 7) == 0 && board != 0;
        let stones = *attempts.at(i + 8);
        if laid && pick == 0 && stones == 0 && k == 0 {
            return (board, i);
        }
        if laid && pick == 1 && stones > best {
            best = stones;
            found = (board, i);
        }
        if laid && pick == 2 && k != 0 {
            return (board, i);
        }
        i += 11 + k.try_into().unwrap();
    }
    found
}

/// cl1. The week's open: the VRF word, the size from the last builders.
#[test]
fn test_gas_cl1_colossus_open() {
    let (colossus, _) = cl_world();
    report("cl1_colossus_open", cl_open(colossus), CEILING_CL_OPEN);
}

/// cl2. A district's raise: 64 cells drawn, 36 holes, the closed structures walked.
#[test]
fn test_gas_cl2_colossus_raise_district() {
    let (colossus, _) = cl_world();
    cl_open(colossus);
    let before = get_available_gas();
    cl_of(colossus).raise(CL_WEEK, 1);
    let gas = before - get_available_gas();
    report("cl2_colossus_raise_district", gas, CEILING_CL_RAISE);
}

/// cl3. The heart's raise: 256 cells drawn, 144 holes.
#[test]
fn test_gas_cl3_colossus_raise_heart() {
    let (colossus, _) = cl_world();
    cl_open(colossus);
    let before = get_available_gas();
    cl_of(colossus).raise(CL_WEEK, 0);
    let gas = before - get_available_gas();
    report("cl3_colossus_raise_heart", gas, CEILING_CL_RAISE_HEART);
}

/// cl4. The fixture's first tile that closes nothing and seals nothing.
#[test]
fn test_gas_cl4_colossus_place() {
    let (colossus, _) = cl_world();
    cl_open(colossus);
    let fixture = cl_fixture();
    let (board, at) = cl_find(@fixture, 0);
    report("cl4_colossus_place", cl_replay(colossus, @fixture, board, at), CEILING_CL_PLACE);
}

/// cl5. The fixture's tile setting the most stones on a district, its board replayed to it.
#[test]
fn test_gas_cl5_colossus_place_stones() {
    let (colossus, _) = cl_world();
    cl_open(colossus);
    let fixture = cl_fixture();
    let (board, at) = cl_find(@fixture, 1);
    let gas = cl_replay(colossus, @fixture, board, at);
    report("cl5_colossus_place_stones", gas, CEILING_CL_PLACE_STONES);
}

/// cl6. The fixture's tile that seals, its board replayed to it.
#[test]
fn test_gas_cl6_colossus_place_seal() {
    let (colossus, _) = cl_world();
    cl_open(colossus);
    let fixture = cl_fixture();
    let (board, at) = cl_find(@fixture, 2);
    assert(at != 0, 'Gas: a seal in the fixture');
    let gas = cl_replay(colossus, @fixture, board, at);
    report("cl6_colossus_place_seal", gas, CEILING_CL_PLACE_SEAL);
}

/// cl7. The worst closing: the heart filled with `WFFFFFFFF` (a forest on every edge, one forest
/// over every tile), its centre hole laid last by a forest tile: 255 tiles walked and set as
/// stones, nine wonders checked. A state written to the bound (the holes' counter left at 2, so
/// the move walks instead of taking the full board's path).
#[test]
fn test_gas_cl7_colossus_place_forest() {
    let (colossus, _) = cl_world();
    cl_open(colossus);
    cl_of(colossus).raise(CL_WEEK, 0);
    let site = ColossusSite {
        opened: true, rings: 1, stones: 512, builders: 0, tiers: 0x3, raised: 13,
    };
    store_felts(
        colossus,
        map_entry_address(selector!("col_sites"), array![CL_WEEK.into()].span()),
        array![ColossusSitePacking::pack(site)].span(),
    );
    let mut grid = GridTrait::new(16);
    let mut cell: u32 = 0;
    while cell < 256 {
        if cell != 8 * 16 + 8 {
            grid.set(cell, code_of(18, 1));
        }
        cell += 1;
    }
    let felts = grid.felts();
    let mut i: u32 = 0;
    for felt in felts {
        store_felts(
            colossus,
            map_entry_address(selector!("col_cells"), array![CL_WEEK.into(), 0, i.into()].span()),
            array![felt].span(),
        );
        i += 1;
    }
    let state = ColossusBoardState { raised: true, holes: 2, stones: 0 };
    store_felts(
        colossus,
        map_entry_address(selector!("col_boards"), array![CL_WEEK.into(), 0].span()),
        array![ColossusBoardPacking::pack(state)].span(),
    );
    // [Setup] A builder whose first card is `WFFFFFFFF`
    let mut player: felt252 = 1;
    while hand_plan(cl_seed(), player, 0) != 18 {
        player += 1;
    }
    let (gas, stones) = cl_place(colossus, player.try_into().unwrap(), 0, 0, 1, 8, 8);
    assert(stones == 256, 'Gas: the whole forest');
    report("cl7_colossus_place_forest", gas, CEILING_CL_PLACE_FOREST);
}

/// cl8. A claim after the week: four tiers (and its place, in the top ten), one call to `Account`.
#[test]
fn test_gas_cl8_colossus_claim() {
    let (colossus, _) = cl_world();
    cl_open(colossus);
    let fixture = cl_fixture();
    let (board, at) = cl_find(@fixture, 1);
    cl_replay(colossus, @fixture, board, at);
    let who = cl_builder(*fixture.attempts.at(at + 1));
    let site = cl_of(colossus).site(CL_WEEK);
    store_felts(
        colossus,
        map_entry_address(selector!("col_sites"), array![CL_WEEK.into()].span()),
        array![ColossusSitePacking::pack(ColossusSite { tiers: 0xf, ..site })].span(),
    );
    start_cheat_block_timestamp_global(cl_start() + paved::schedule::clock::WEEK_S.into() + 100);
    start_cheat_caller_address(colossus, who);
    let before = get_available_gas();
    let cobbles = cl_of(colossus).claim(array![CL_WEEK]);
    let gas = before - get_available_gas();
    stop_cheat_caller_address(colossus);
    assert(cobbles >= 75, 'Gas: the four tiers');
    report("cl8_colossus_claim", gas, CEILING_CL_CLAIM);
}

/// cl9. A seal search's round at the middle of a district's start: every hole within 3 steps.
#[test]
fn test_gas_cl9_colossus_dead_district() {
    let mut grid = draw_board(cl_seed(), 1, 8, 36, 0);
    let before = get_available_gas();
    let dead = grid.dead_near(array![3 * 8 + 3].span());
    let gas = before - get_available_gas();
    assert(dead.len() == 0, 'Gas: no dead hole at start');
    report("cl9_colossus_dead_district", gas, CEILING_CL_DEAD_DISTRICT);
}

/// cl10. The same at the middle of the heart's start.
#[test]
fn test_gas_cl10_colossus_dead_heart() {
    let mut grid = draw_board(cl_seed(), 0, 16, 144, 0);
    let before = get_available_gas();
    let dead = grid.dead_near(array![8 * 16 + 8].span());
    let gas = before - get_available_gas();
    assert(dead.len() == 0, 'Gas: no dead hole at start');
    report("cl10_colossus_dead_heart", gas, CEILING_CL_DEAD_HEART);
}
