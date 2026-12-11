import challengeAbi from "../../../contracts/abis/Challenge.json";
import accountAbi from "../../../contracts/abis/Account.json";
import missionsAbi from "../../../contracts/abis/Missions.json";
import avatarAbi from "../../../contracts/abis/Avatar.json";
import matchmakerAbi from "../../../contracts/abis/Matchmaker.json";
import faucetAbi from "../../../contracts/abis/Faucet.json";
import pavedTokenAbi from "../../../contracts/abis/PavedToken.json";
import economyAbi from "../../../contracts/abis/Economy.json";
import vaultAbi from "../../../contracts/abis/Vault.json";
// v1's `Rewards` (#642) left the contracts with #1187 (the chests are `Account`'s): its ABI is frozen here, as it was removed
// (`contracts/abis/Rewards.json` at 2b315198d), for the v1 village's client until that client goes too. No deployment holds it.
import rewardsAbi from "./legacy/rewards-v1.abi.json";
// v1's `Village` (#640: parcels, forced placement, demolition) left the contracts with #1189 (the village v2: layouts round the
// Town Hall), and v1's `Arena` lost the snapshot's parcels with it: both ABIs are frozen here, as they were removed or changed
// (`contracts/abis/Village.json` and `Arena.json` at bc65c550b), for the v1 village's and attack's client until it goes too.
// No deployment holds them.
import villageAbi from "./legacy/village-v1.abi.json";
import arenaAbi from "./legacy/arena-v1.abi.json";
import storyAbi from "../../../contracts/abis/Story.json";
// The Puzzle and the weekly events (#1329): `Trial` (the Puzzle's games and the events' games), `Tournament`, `Guild` (the guilds
// and the Joust), `Voyage` (the Expedition), `Masterpiece` and `Colossus`, each with its module (`trial.ts`...).
import trialAbi from "../../../contracts/abis/Trial.json";
import tournamentAbi from "../../../contracts/abis/Tournament.json";
import guildAbi from "../../../contracts/abis/Guild.json";
import voyageAbi from "../../../contracts/abis/Voyage.json";
import masterpieceAbi from "../../../contracts/abis/Masterpiece.json";
import colossusAbi from "../../../contracts/abis/Colossus.json";
import { AbiCodec, type Abi } from "./codec";

/**
 * The native contracts the writer and the views call, as named in `contracts/abis/` and in the deployments file. `Setup`
 * (D-24, D-25) was split in two (#1182): `Account` holds what a player owns (the Cobbles, the packs) and `Missions` the
 * quests, the achievements, the free-game credits, the XP and the tutorial claim; both are optional in a deployment (`deployment.ts`).
 * `Avatar` (#627) holds the avatar items, each player's avatar and the tile skins; it is optional too. `Village` (#640) and `Rewards` (#642) hold the player's village,
 * its rewards and the tiers; both are optional. `Matchmaker` (#639, #644) and `Arena` (#643) hold the PvP: the opponents drawn, the
 * crowns, the leagues, the attacks; both are optional. `Story` (#1192) holds the campaigns, the levels and each player's stars;
 * optional too. The Puzzle and the weekly events (#1329) are `Trial`, `Tournament`, `Guild`, `Voyage`, `Masterpiece` and `Colossus`:
 * every one optional (`EVENT_CONTRACTS`), each read and written through its own module (`docs/architecture/chain-conventions.md`).
 */
export type ContractName =
  | "Challenge"
  | "Account"
  | "Missions"
  | "Avatar"
  | "Village"
  | "Rewards"
  | "Matchmaker"
  | "Arena"
  | "Story"
  | EventContractName;

/** The contracts of the Puzzle and the weekly events (#1329), all optional in a deployment. */
export type EventContractName = "Trial" | "Tournament" | "Guild" | "Voyage" | "Masterpiece" | "Colossus";

export const EVENT_CONTRACTS: readonly EventContractName[] = ["Trial", "Tournament", "Guild", "Voyage", "Masterpiece", "Colossus"];

export const ABIS: Record<ContractName, Abi> = {
  Challenge: challengeAbi as Abi,
  Account: accountAbi as Abi,
  Missions: missionsAbi as Abi,
  Avatar: avatarAbi as Abi,
  Village: villageAbi as Abi,
  Rewards: rewardsAbi as Abi,
  Matchmaker: matchmakerAbi as Abi,
  Arena: arenaAbi as Abi,
  Story: storyAbi as Abi,
  Trial: trialAbi as Abi,
  Tournament: tournamentAbi as Abi,
  Guild: guildAbi as Abi,
  Voyage: voyageAbi as Abi,
  Masterpiece: masterpieceAbi as Abi,
  Colossus: colossusAbi as Abi,
};

export type Codecs = Record<ContractName, AbiCodec>;

export function createCodecs(abis: Record<ContractName, Abi> = ABIS): Codecs {
  return {
    Challenge: new AbiCodec(abis.Challenge),
    Account: new AbiCodec(abis.Account),
    Missions: new AbiCodec(abis.Missions),
    Avatar: new AbiCodec(abis.Avatar),
    Village: new AbiCodec(abis.Village),
    Rewards: new AbiCodec(abis.Rewards),
    Matchmaker: new AbiCodec(abis.Matchmaker),
    Arena: new AbiCodec(abis.Arena),
    Story: new AbiCodec(abis.Story),
    Trial: new AbiCodec(abis.Trial),
    Tournament: new AbiCodec(abis.Tournament),
    Guild: new AbiCodec(abis.Guild),
    Voyage: new AbiCodec(abis.Voyage),
    Masterpiece: new AbiCodec(abis.Masterpiece),
    Colossus: new AbiCodec(abis.Colossus),
  };
}

// The economy's contracts (P8, `docs/architecture/economy.md`), apart from the three above: their addresses are
// optional until CORE deploys them, so a deployment without them keeps working (`economy/deployment.ts`).

/**
 * All of them are CORE's committed ABIs: `PavedToken` and `Vault` (E1), `Economy` (E2), and `Challenge` with the paid
 * `spawn(stake, referrer, min_out)` (E3). `USDC` is `Faucet.json`: the ERC20 interface (`approve`, `balance_of`,
 * `allowance`) the real USDC exposes too, plus the mock's faucet `mint`.
 */
export type EconomyContractName = "Economy" | "PavedToken" | "Vault" | "USDC" | "Challenge";

export const ECONOMY_ABIS: Record<EconomyContractName, Abi> = {
  Economy: economyAbi as Abi,
  PavedToken: pavedTokenAbi as Abi,
  Vault: vaultAbi as Abi,
  USDC: faucetAbi as Abi,
  Challenge: challengeAbi as Abi,
};

export type EconomyCodecs = Record<EconomyContractName, AbiCodec>;

export function createEconomyCodecs(abis: Record<EconomyContractName, Abi> = ECONOMY_ABIS): EconomyCodecs {
  return {
    Economy: new AbiCodec(abis.Economy),
    PavedToken: new AbiCodec(abis.PavedToken),
    Vault: new AbiCodec(abis.Vault),
    USDC: new AbiCodec(abis.USDC),
    Challenge: new AbiCodec(abis.Challenge),
  };
}

/** `Faucet.json`: the faucet's (devnet, Sepolia) `mint(recipient, amount)` is in it (`PavedWriter.mint`). */
export const FAUCET_ABI = faucetAbi as Abi;

/**
 * What one faucet call mints: 100 USDC (6 decimals), enough for every stake of a day's games. Far under the contract's
 * caps (10,000 USDC a call, 20,000 USDC an address in total, `contracts/src/mocks/usdc.cairo`), which still end the
 * faucet for an address after 200 calls: `FaucetCapError`.
 */
export const FAUCET_USDC_AMOUNT = 100_000_000n;
