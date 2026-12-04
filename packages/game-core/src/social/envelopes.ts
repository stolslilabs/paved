// The rules of the end-to-end encryption that need no key (#997, #1221): which envelopes are replays, what a report reveals, and
// when a guild needs a new epoch. Pure, with no primitive: in the barrel, so that a client that seals and opens with the
// services' `protocol` crate (`@paved/protocol`, WASM) applies them without `e2e.ts`. `e2e.ts` re-exports them.

import { bytesToHex } from "@noble/hashes/utils";
import type { EnvelopeHeader, EpochMember, EpochRecord } from "./e2e";
import { playerKey } from "./follow";

/** A report reveals the reported message and this many before it (#997, open point 3's default). */
export const E2E_REPORT_BEFORE = 5;

/**
 * Which envelopes of a conversation are replays, in the order the conversation keeps them (oldest first): true for one whose
 * sender's counter repeats a counter of theirs before it, or is not above it. The associated data stops a counter from being
 * changed; this stops a sealed message from being stored or relayed twice (#997, point 3). The first copy stays readable.
 * Pass only the headers of envelopes that opened (`open`): a header is authenticated by its envelope, so a forged counter
 * on one that does not open must not move its sender's count, or it would make their next messages look like replays.
 */
export function replayedEnvelopes(headers: readonly Pick<EnvelopeHeader, "sender" | "counter">[]): boolean[] {
  const last = new Map<string, number>();
  return headers.map((h) => {
    const sender = playerKey(h.sender);
    const before = last.get(sender);
    if (!Number.isSafeInteger(h.counter) || h.counter < 1 || (before !== undefined && h.counter <= before)) return true;
    last.set(sender, h.counter);
    return false;
  });
}

/**
 * Whether a guild's conversation needs a new epoch for its members now: none yet, or its members are not the latest epoch's (a
 * joining, a kick or a leave), or one of them has another key since (a new version, or another key of the same version, as a
 * device that lost its keys makes). A kicked or departed member cannot open the next one.
 */
export function epochDue(latest: EpochRecord | null, members: readonly EpochMember[]): boolean {
  if (!latest) return members.length > 0;
  const now = new Map(members.map((m) => [playerKey(m.player), m.key] as const));
  if (now.size !== latest.members.length) return true;
  return latest.members.some((p) => {
    const key = now.get(p);
    const wrap = latest.wraps[p];
    return !key || !wrap || key.version !== wrap.version || bytesToHex(key.publicKey) !== wrap.publicKey;
  });
}

/**
 * What a report reveals of a conversation (its messages oldest first): the reported message and the `E2E_REPORT_BEFORE`
 * before it, oldest first; empty when it is not there.
 */
export function reportReveal<T extends { id: string }>(messages: readonly T[], reported: string, before = E2E_REPORT_BEFORE): T[] {
  const at = messages.findIndex((m) => m.id === reported);
  return at < 0 ? [] : messages.slice(Math.max(0, at - before), at + 1);
}
