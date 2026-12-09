// The scheme of before #1220, for a chat this device stored then (versions 2 and 3, `chat.ts`): opened with it once, and sealed
// and wrapped again with the current one (`../encryption.ts`), so that its history stays readable. The services' crate never
// carried that scheme, so its code is game-core's `e2e.ts`, loaded here alone by `import()`, and only when the stored chat is of
// such a version (`MockLedger.chatReady`): a chat of today never fetches it (#1221).

import type * as E2e from "@paved/game-core/e2e";

export type LegacyEpochRecord = E2e.LegacyEpochRecord;
type Legacy = Pick<typeof E2e, "isLegacyEpoch" | "legacyConversationKey" | "openLegacy" | "openLegacyEpoch" | "rewrapEpoch">;

let loaded: Legacy | null = null;

/** Loads the scheme of before #1220 (once). */
export async function loadLegacyChat(): Promise<void> {
  loaded ??= await import("@paved/game-core/e2e");
}

/** The scheme of before #1220, once `loadLegacyChat` resolved. A call before is a bug of the caller: it throws. */
export function legacyChat(): Legacy {
  if (!loaded) throw new Error("mock chat: the scheme of before #1220 is not loaded (await loadLegacyChat() first)");
  return loaded;
}
