import { ViewError, type EventIndexer, type EventViews, type EventWrites } from "@paved/chain";
import type { PublicProfile } from "../social-source";

// The chain's sources of the Puzzle and the weekly events (#1329, `docs/architecture/chain-conventions.md`): each mode's source
// (`chain/<mode>.ts`) implements the interface its mock implements (`data/<mode>-source.ts`), on `@paved/chain`'s views and the
// signer's writes (`PavedClient.play`, `playWrites`) and on the Rust indexer's routes (`EventIndexer`). `play-client.ts` builds
// them on the app's deployment; a test builds them on fakes.

/** What a mode's chain source reads and writes with. */
export interface PlayChain {
  views: EventViews;
  /** The signer's writes; refused without a signer that writes on chain. */
  writes(): EventWrites;
  /** The indexer's event routes; refused without an indexer (`VITE_INDEXER_URL`). */
  indexer(): EventIndexer;
  /** The chain's time, in seconds since the epoch (the latest block's). */
  now(): Promise<number>;
}

/** A player as the event screens show them on chain: the indexer's name, nothing of the village (read apart). */
export const chainProfile = (address: string, name: string | null = null): PublicProfile => ({
  address,
  name,
  look: null,
  level: 0,
  crowns: 0,
  league: 0,
  score: 0,
  lastSeen: 0,
});

/** The refusal of a read for an id with no game, as the mock's (`game-not-found`). */
export const noGame = (what: string): ViewError => new ViewError("game-not-found", `${what}: game does not exist`);

/** Whether a player id is none (`0x0`). */
export const isNone = (id: string): boolean => BigInt(id) === 0n;
