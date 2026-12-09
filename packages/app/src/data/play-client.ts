import { EventIndexer, PavedWriter, createIndexerClient, type EventContractName } from "@paved/chain";
import { chainClient } from "./chain-client";
import { chainColossus } from "./chain/colossus";
import { chainExpedition } from "./chain/expedition";
import { chainJoust } from "./chain/joust";
import { chainMasterpiece } from "./chain/masterpiece";
import { chainPuzzle } from "./chain/puzzle";
import { chainTournament } from "./chain/tournament";
import type { PlayChain } from "./chain/play";
import type { GameSigner, PlaySources } from "./sources";

// The chain's sources of the Puzzle and the weekly events (#1329), on the app's deployment. Loaded with the chain's chunk
// (`routes/sources.ts`' `lazyPlay`), never in the first bundle. A mode is the chain's where the deployment names its contracts;
// elsewhere (a network whose classes predate it) `playSource` answers null and the mock's source answers in its place.

export type PlayMode = keyof PlaySources;

/** The contracts a mode plays on: all must be deployed for the chain to serve it. */
export const PLAY_CONTRACTS: Record<PlayMode, readonly EventContractName[]> = {
  puzzle: ["Trial"],
  joust: ["Trial", "Guild"],
  tournament: ["Trial", "Tournament"],
  expedition: ["Voyage"],
  masterpiece: ["Masterpiece"],
  colossus: ["Colossus"],
};

/** The builders of the chain's sources, by mode; a mode not here is the mock's on every network. */
const BUILDERS: { [M in PlayMode]?: (chain: PlayChain) => NonNullable<PlaySources[M]> } = {
  puzzle: chainPuzzle,
  joust: chainJoust,
  tournament: chainTournament,
  expedition: chainExpedition,
  masterpiece: chainMasterpiece,
  colossus: chainColossus,
};

/** Why an event read fails in a build without an indexer. */
const NO_INDEXER = "No indexer: VITE_INDEXER_URL is not set in this build";

let indexer: EventIndexer | null | undefined;

/** The `PlayChain` of a signer on the app's client. */
export function playChain(signer: GameSigner | null): PlayChain {
  const client = chainClient();
  return {
    views: client.play,
    writes: () => {
      if (!(signer instanceof PavedWriter)) throw new Error("Connect to play: this account cannot write on chain");
      return client.playWrites(signer);
    },
    indexer: () => {
      if (indexer === undefined) {
        const reader = createIndexerClient(import.meta.env.VITE_INDEXER_URL);
        indexer = reader ? new EventIndexer(reader) : null;
      }
      if (!indexer) throw new Error(NO_INDEXER);
      return indexer;
    },
    now: () => client.now(),
  };
}

type Built = Partial<{ [M in PlayMode]: PlaySources[M] | null }>;

/** The sources built, by signer (null: no account): one source per mode and signer, so what it keeps lasts between calls. */
const bySigner = new WeakMap<GameSigner, Built>();
const unsigned: Built = {};

/**
 * The chain's source of `mode` for `signer`, or null where the deployment lacks its contracts (or the chain has no source for it).
 * Built once per signer and kept: a source holds what its writes' receipts said until the indexer has it (the Expedition's draw of
 * the day, its cards' map), and `routes/sources.ts`' `lazyPlay` asks for it at each call.
 */
export function playSource<M extends PlayMode>(mode: M, signer: GameSigner | null): PlaySources[M] | null {
  let built = signer ? bySigner.get(signer) : unsigned;
  if (!built) {
    built = {};
    if (signer) bySigner.set(signer, built);
  }
  if (!(mode in built)) built[mode] = buildSource(mode, signer) as Built[M];
  return built[mode] as PlaySources[M] | null;
}

function buildSource<M extends PlayMode>(mode: M, signer: GameSigner | null): PlaySources[M] | null {
  const build = BUILDERS[mode];
  if (!build) return null;
  const { addresses } = chainClient().deployment;
  if (!PLAY_CONTRACTS[mode].every((name) => addresses[name])) return null;
  return build(playChain(signer)) as PlaySources[M];
}
