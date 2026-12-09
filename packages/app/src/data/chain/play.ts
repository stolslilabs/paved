import { RefusedError, ViewError, holdsRevert, type EventIndexer, type EventViews, type EventWrites } from "@paved/chain";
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

/** A contract's refusal, by its client code and its revert text. */
export interface Refusal {
  reason: string;
  revert: string;
}

/** Whether `error` is the refusal `refusal`: a `RefusedError` of its code, or a write's error that carries its revert text. */
export const isRefusal = (error: unknown, refusal: Refusal): boolean =>
  (error instanceof RefusedError && error.reason === refusal.reason) || (error instanceof Error && holdsRevert(error.message, refusal.revert));

/** Runs a write anyone may send, once: its refusal for being sent already (`done`, another player first) is the state wanted. */
export async function once(write: () => Promise<unknown>, done: Refusal): Promise<void> {
  try {
    await write();
  } catch (error) {
    if (!isRefusal(error, done)) throw error;
  }
}

/** Sends `write`: true once it lands, false when the contract refuses it as `done` (another player took the step first). */
export async function sent(write: () => Promise<unknown>, done: Refusal): Promise<boolean> {
  try {
    await write();
    return true;
  } catch (error) {
    if (!isRefusal(error, done)) throw error;
    return false;
  }
}

/**
 * Sends `write`; when the contract refuses it for a step nobody took yet (`missing`: a week not drawn, not paired, not settled),
 * takes that step (`first`, which anyone may send) and sends `write` again. The step costs nothing when it was taken already, and a
 * player never waits on another one to take it (#1329).
 */
export async function afterStep<T>(write: () => Promise<T>, missing: Refusal, first: () => Promise<unknown>): Promise<T> {
  try {
    return await write();
  } catch (error) {
    if (!isRefusal(error, missing)) throw error;
    await first();
    return write();
  }
}
