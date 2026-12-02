import { useRef } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import type { CobbleAccount, PavedWriter, WriteResult } from "@paved/chain";
import { cobbleKeys } from "./cobbles";
import { queryKeys } from "./keys";
import { useDataSources, type DataSources } from "./sources";

// "Play free" (home, play): `Challenge.spawn_free()` spends one of the free-game credits (`Missions.record(player).credits`,
// earned on the missions page) and spawns a Challenge game with `GameSpawned.price` 0. The receipt gives the game's id, which
// the pages open as `/game/:id`. Nothing polls: the credits in the cache follow the receipt, then the reads it touched are
// read again.

/** A refusal's text for the player: the chain package keeps saying "quests page" (its identifiers are unchanged), the screens say missions. */
export const freeGameMessage = (e: unknown): string => (e instanceof Error ? e.message : String(e)).replace("the quests page", "the missions page");

/** The signer's free spawn, or null: no signer, or one without it (read only). */
export type FreeSigner = Pick<PavedWriter, "address" | "spawnFree">;

export function freeSigner(sources: Pick<DataSources, "signer">): FreeSigner | null {
  const signer = sources.signer as (Partial<FreeSigner> & { address: string }) | null | undefined;
  return signer && typeof signer.spawnFree === "function" ? (signer as FreeSigner) : null;
}

/**
 * Play free for the connected account. `spend()` sends the spawn and resolves with the new game's id; it resolves null,
 * sending nothing, while a spend is on its way or without a signer that can (a guest, a read only one). A refusal
 * (`NoCreditError`, `FreeSpawnPausedError`, a rejected signature) is `error`, and `spend` rejects with it. After a receipt the
 * credits in the cache go down by one and the player's games are read again; after a refusal the credits and the pause are
 * (the chain's answer may differ from the page's).
 */
export function usePlayFree(playerId: string | null) {
  const sources = useDataSources();
  const spender = freeSigner(sources);
  const client = useQueryClient();
  // Set at once, not by a render: a second tap before the page re-renders must not reach the writer (it would refuse it).
  const sending = useRef(false);
  const mutation = useMutation<WriteResult & { gameId: number }, Error, void>({
    mutationFn: () => (spender ? spender.spawnFree() : Promise.reject(new Error("Connect to play free"))),
    onSuccess: () => {
      if (playerId) client.setQueryData<CobbleAccount | null>(cobbleKeys.account(playerId), (a) => (a ? { ...a, credits: Math.max(0, a.credits - 1) } : a));
    },
    onSettled: (_result, error) => {
      void client.invalidateQueries({ queryKey: cobbleKeys.all });
      if (!error && playerId) {
        void client.invalidateQueries({ queryKey: queryKeys.chain.activeGame(playerId) });
        void client.invalidateQueries({ queryKey: queryKeys.chain.playerGames(playerId) });
      } else {
        void client.invalidateQueries({ queryKey: queryKeys.chain.spawnPaused() });
      }
    },
  });
  return {
    /** A signer that can spend a credit is connected. */
    available: spender !== null,
    spending: mutation.isPending,
    error: mutation.error,
    spend: async (): Promise<number | null> => {
      if (!spender || sending.current) return null;
      sending.current = true;
      try {
        return (await mutation.mutateAsync()).gameId;
      } finally {
        sending.current = false;
      }
    },
  };
}
