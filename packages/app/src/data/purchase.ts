import { useCallback, useEffect, useRef, useState } from "react";
import { keepPreviousData, useMutation, useMutationState, useQuery, useQueryClient, type UseQueryResult } from "@tanstack/react-query";
import {
  PackOutcomeUnknownError,
  PackPriceChangedError,
  PackRefusedError,
  PoolPriceMovedError,
  PoolQuoteBelowFloorError,
  PurchaseOutcomeUnknownError,
  PurchasePriceChangedError,
  SendUnconfirmedError,
  SpawnPausedError,
  SwapBelowMinOutError,
  WalletRejectedError,
  WriteError,
  minOutFor,
  packSwapInput,
  readPacks,
  swapInputOf,
  type CobbleAccount,
  type GameViews,
  type PackBought,
  type PackPurchaseRequest,
  type PackView,
  type PackViews,
  type PurchaseRequest,
  type QuoteView,
  type SplitView,
  type WriteResult,
} from "@paved/chain";
import { estimatedReference } from "@paved/game-core";
import type { PurchaseRefusal } from "../components/containers/purchase-notices";
import { useGuardRate, usePoolQuote } from "./chain";
import { cobbleKeys, cobbleViews } from "./cobbles";
import { addressKey, queryKeys } from "./keys";
import { useDataSources, type Purchases } from "./sources";
import { clearTimedOutPurchase, currentRecord, newSendId, recordOwnSend, restorePurchase, useUnknownPurchase, writeUnknownPurchase, type PurchaseKind } from "./unknown-purchase";

// The purchase page's data and writes (P7b, section 6.4): the game's stake (`EconomyWriter.purchase`: the approve and
// `Challenge.spawn(stake, referrer, min_out)`) and the packs of Cobbles (`PackBuyer.buy`: the approve and `Account.buy_pack`).
// The packs are read from the chain's `Account.pack`, not the indexer's `/v1/packs`: `buy_pack` charges the contract's price,
// which the buyer reads again at send, and the chain has a change of price before the indexer does. After a receipt its
// events go into the cache, then one invalidation reconciles; nothing polls.

/** The keys of the packs' read, `[domain, read]` as `keys.ts`'s. */
export const packKeys = {
  /** `Account.pack` of ids 1 to 8, the packs on sale. */
  packs: () => ["chain", "packs"] as const,
};

/** The sources' pack view, or null: `GameViews` does not require it (as the Cobbles views, `cobbleViews`). */
export function packViews(views: GameViews): PackViews | null {
  const v = views as GameViews & Partial<PackViews>;
  return typeof v.pack === "function" ? (v as PackViews) : null;
}

/** The packs on sale, cheapest first (`Account.pack`); null without the pack view. */
export function usePacks(): UseQueryResult<readonly PackView[] | null> {
  const { views } = useDataSources();
  const packs = packViews(views);
  return useQuery({ queryKey: packKeys.packs(), queryFn: async (): Promise<readonly PackView[] | null> => (packs ? readPacks(packs) : null) });
}

/**
 * The referrer the page sends: the `?ref=` address, or null when there is none, it is not an address, or it is the
 * player's own (the contract would not pay it). The writers check it again (`referrerOf`).
 */
export function referrerParam(ref: string | null, self: string | null): string | null {
  if (!ref || !/^0x[0-9a-fA-F]{1,64}$/.test(ref)) return null;
  const value = BigInt(ref);
  if (value === 0n || (self !== null && value === BigInt(self))) return null;
  return `0x${value.toString(16)}`;
}

/** What a confirm sends, from a fresh read: the `min_out` of the pool's quote less 1 %, or null until read. */
export interface Confirmable {
  minOut: bigint | null;
  isPending: boolean;
  error: Error | null;
}

/**
 * The pool's quote of a swap of `swapIn` USDC as the `min_out` a confirm sends, with the quote itself (`poolOut`, the
 * reward estimate's); disabled while `swapIn` is null.
 */
function useMinOut(swapIn: bigint | null): Confirmable & { poolOut: bigint | null } {
  const pool = usePoolQuote(swapIn);
  const out = pool.data;
  const poolOut = out === undefined || out === null || out === 0n ? null : out;
  return {
    minOut: poolOut === null ? null : minOutFor(poolOut),
    poolOut,
    isPending: swapIn !== null && pool.isPending && !pool.error,
    error: pool.error,
  };
}

/**
 * A stake's quote (`Economy.quote`, `useQuote`'s key) and its `min_out`: the swap of the price, less the referral when
 * `referred`. While a new stake's quote is read the last one stays shown (the page keeps its scene) and the confirm waits:
 * `isPending` until the stake's own quote and its `min_out` are read.
 *
 * `reference` is the `R` this purchase would store now (#705): the burn's share of the pool's quote, guarded at the guard's
 * rate, boosted by the stake, times `F` (`estimatedReference`). Null until the stake's own quote, its pool quote and the rate
 * are read; the confirm never waits for it. `referenceError` is why it cannot be estimated: the guard's rate or the pool's
 * quote failed (after its retry), or the pool cannot fill the swap. `R` then stays null without being pending.
 *
 * `priceInPaved` (PLAY-PAGE: the score that wins the price back) is what the stake's price is worth in PAVED at the guard's rate
 * (`Economy.rate`, PAVED base units per USDC base unit x 1e18), the economy's own price; null until the quote and the rate are read.
 */
export function useStakeQuote(
  stake: number,
): { quote: UseQueryResult<QuoteView | null>; reference: bigint | null; referenceError: Error | null; priceInPaved: bigint | null } & Confirmable {
  const { economy } = useDataSources();
  const quote = useQuery({
    queryKey: queryKeys.chain.quote(stake),
    queryFn: () => (economy ? economy.quote(stake) : null),
    placeholderData: keepPreviousData,
  });
  const rate = useGuardRate();
  const current = quote.isPlaceholderData ? null : (quote.data ?? null);
  // The burn quote alone is swapped, with or without a referrer (D-31): the margin goes to the Vault in USDC.
  const swapIn = current ? swapInputOf(current) : null;
  const { poolOut, ...confirmable } = useMinOut(swapIn);
  const reference =
    current && swapIn !== null && poolOut !== null && rate.data != null
      ? estimatedReference({ poolOut, swapIn, burnQuote: current.burnQuote, rate: rate.data, stake, factorBps: current.factor })
      : null;
  const referenceError =
    reference !== null
      ? null
      : (rate.error ??
        (swapIn === null ? null : (confirmable.error ?? (!confirmable.isPending && poolOut === null ? new Error(REFERENCE_POOL_EMPTY) : null))));
  const priceInPaved = current && rate.data != null ? (current.price * rate.data) / 10n ** 18n : null;
  return { quote, ...confirmable, reference, referenceError, priceInPaved, minOut: current ? confirmable.minOut : null, isPending: quote.isPlaceholderData || confirmable.isPending };
}

/** The pool's `quote_swap` answered 0: the swap cannot fill now, so no `R` can be estimated from it. */
export const REFERENCE_POOL_EMPTY = "The pool cannot fill this stake's swap now.";

/** A pack's `min_out`: the swap of its burn quote (`split.burn` of the price, D-31), with or without a referrer. */
export function usePackQuote(pack: PackView | null, split: SplitView | null): Confirmable {
  return useMinOut(pack && split ? packSwapInput(pack.price, split) : null);
}

/** The purchases of the connected signer, or null: no signer, or no economy (`DataSources.purchases`). */
function usePurchases(): Purchases | null {
  const { signer = null, purchases = null } = useDataSources();
  return signer && purchases ? purchases(signer) : null;
}

/**
 * The referrer a purchase of `kind` sends for the link's `ref` (`Purchases.referrer`): null for none. `dropped` is a link
 * referrer the purchase will not send (the contracts would not pay it), which the page says. A guest's is the link's own,
 * until a signer can tell; `isPending` while the signer's answer is read (Pay waits for it).
 */
export function useEffectiveReferrer(kind: "game" | "pack", ref: string | null): { referrer: string | null; dropped: boolean; isPending: boolean } {
  const { signer = null } = useDataSources();
  const buyer = usePurchases();
  const query = useQuery({
    queryKey: ["chain", "economy", "referrer", kind, ref ?? "", signer ? addressKey(signer.address) : ""],
    queryFn: () => (buyer && ref ? buyer.referrer(kind, ref) : null),
    enabled: buyer !== null && ref !== null,
  });
  if (!buyer || ref === null) return { referrer: ref, dropped: false, isPending: false };
  // An answer read once is kept over a later failed refetch.
  if (query.data !== undefined) return { referrer: query.data, dropped: query.data === null, isPending: false };
  // A failed first check keeps the link's referrer: the writers check it again and refuse it with their message.
  if (query.error) return { referrer: ref, dropped: false, isPending: false };
  return { referrer: ref, dropped: false, isPending: true };
}

/**
 * How long a wallet may take to answer a purchase before the page stops waiting: 5 minutes. A prompt the player reads, signs
 * and sees included takes a minute or two on a slow network, so a shorter limit would call a slow but honest send "unknown";
 * a promise still pending after 5 minutes is the wallet's hang (a closed popup, a dead extension), which would otherwise hold
 * Pay on "Confirm in your wallet" for good.
 */
export const PURCHASE_TIMEOUT_MS = 300_000;

/**
 * The wallet did not answer in `PURCHASE_TIMEOUT_MS`: the purchase may still be signed and land, so the outcome is unknown.
 * It carries no hash (none was given), so nothing can be checked by receipt. The hash-less hold under the sender, written
 * when the send started (`heldSend`), stays, so Pay stays held across a reconnect (a new writer) and a reload, until the send's late
 * answer arrives or the player confirms, after reading their balance and games, that nothing landed. A Buy again after that
 * confirm is still refused by the writer ("Another write is pending") while the hung send holds the account's write.
 */
export class PurchaseTimedOutError extends Error {
  /** `sendId` tells which send timed out: its late answer clears this error and no other send's. */
  constructor(readonly sendId = 0) {
    super(`Your wallet did not answer in ${PURCHASE_TIMEOUT_MS / 60_000} minutes: the purchase may still go through. Check your wallet and your balance before buying again.`);
    this.name = "PurchaseTimedOutError";
  }
}

/** What a send answered after the page stopped waiting for it. */
export type LateAnswer<T> = { value: T } | { error: Error };

/**
 * `send`'s answer, or `PurchaseTimedOutError` (tagged with `id`) when it is still pending after `ms`. `onTimeout` runs then.
 * The send itself is not cancelled: its late answer goes to `onLate` (a hash that arrives at minute 6 must still be
 * recorded). The timer is not cleared on unmount: it fires once and settles a promise nobody waits for, which is harmless.
 */
export function withPurchaseTimeout<T>(
  send: Promise<T>,
  { ms = PURCHASE_TIMEOUT_MS, id = 0, onTimeout, onLate }: { ms?: number; id?: number; onTimeout?: () => void; onLate?: (answer: LateAnswer<T>) => void } = {},
): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      onTimeout?.();
      reject(new PurchaseTimedOutError(id));
    }, ms);
    send.then(
      (value) => {
        if (timedOut) return onLate?.({ value });
        clearTimeout(timer);
        resolve(value);
      },
      (error: unknown) => {
        const failure = error instanceof Error ? error : new Error(String(error));
        if (timedOut) return onLate?.({ error: failure });
        clearTimeout(timer);
        reject(error);
      },
    );
  });
}

const nowSeconds = (): number => Math.floor(Date.now() / 1000);

/** The outcome of a send is unknown: the player must see the reconciling reads before buying again. */
const outcomeUnknown = (error: Error | null): error is WriteError =>
  (error instanceof PurchaseOutcomeUnknownError || error instanceof PackOutcomeUnknownError) && !!error.transactionHash;

/**
 * The wallet or the node failed in a way that does not show nothing was sent (`SendUnconfirmedError`: a timeout, a lost
 * connection): the transaction may land, with no hash to read. Held as a send the wallet never answered.
 */
const maybeSent = (error: Error | null): error is SendUnconfirmedError => error instanceof SendUnconfirmedError;

/** The receipt of an unknown purchase, once read: it landed, or it reverted (nothing moved). */
export type PurchaseResolution = "succeeded" | "reverted";

/**
 * The re-checks of a receipt that still reads unknown (`TXN_HASH_NOT_FOUND`: the node has not seen it yet, or has dropped it):
 * 5 s after the first check, 10 s after that, then 20 s; then the hold waits for the player (Check again, or the confirm).
 */
export const PURCHASE_RECHECK_MS: readonly number[] = [5_000, 10_000, 20_000];

let recheckMs: readonly number[] = PURCHASE_RECHECK_MS;

/** Shorter re-checks for a test of the page on real timers; null restores `PURCHASE_RECHECK_MS`. */
export function setPurchaseRecheckForTests(ms: readonly number[] | null): void {
  recheckMs = ms ?? PURCHASE_RECHECK_MS;
}

/** What a check of an unknown purchase answered: its receipt, or, for a send the wallet never answered, only the reads. */
type CheckAnswer = PurchaseResolution | "unknown" | "timed-out";

/**
 * The hold of a purchase whose outcome is unknown (`unknown-purchase.ts`: recorded per player and kind, so it survives a
 * remount, a reload, a reconnect and a second tab). While a record exists the check reads the transaction's receipt and the
 * reads that tell whether it landed (a game: the player's USDC balance, their Challenge games and the active game; a pack:
 * the Cobbles account and the USDC balance), each with `fetchQuery`, so a key not in the cache is read too. A record without
 * a hash (the wallet never answered) has no receipt: only those reads. `held` for as long as the record exists, until the
 * player confirms that those reads show no purchase (`confirmNone`, offered once `unresolved`): a receipt that still reads
 * unknown is read again after 5 s, 10 s and 20 s (`PURCHASE_RECHECK_MS`, `checking` meanwhile), then `unresolved` (Check
 * again with `checkAgain`); a failed check is `failed` (Retry with `retry`, or Dismiss with `dismissFailed` once the record is
 * no longer `waiting`). After the confirm only a deliberate Buy again sends (`clear` first). A receipt that reads
 * (`resolved`) clears the record.
 */
export function usePurchaseHold(kind: PurchaseKind, playerId: string | null, sending = false) {
  const { unknown, isPending, unsaved, clear } = useUnknownPurchase(playerId, kind);
  const buyer = usePurchases();
  const { economy, events, views } = useDataSources();
  const client = useQueryClient();
  const [resolved, setResolved] = useState<PurchaseResolution | null>(null);
  const hash = unknown?.hash ?? null;
  // One check per record: a hash-less record is told apart by its time of sending.
  const record = unknown ? (hash ?? `timed-out:${unknown.id ?? unknown.at}`) : "";
  // A hash-less record under the wallet's limit is a send whose prompt may still be open (another tab, a reload): it waits,
  // and "It did not land" is not offered until the limit passes (a second purchase would race the open prompt).
  const deadline = unknown && hash === null ? unknown.at * 1000 + PURCHASE_TIMEOUT_MS : 0;
  const waiting = deadline > Date.now();
  const [, setExpired] = useState(0);
  // Renders again once the limit passes.
  useEffect(() => {
    if (!waiting) return;
    const timer = setTimeout(() => setExpired((n) => n + 1), deadline - Date.now());
    return () => clearTimeout(timer);
  }, [waiting, deadline]);
  const [rechecks, setRechecks] = useState(0);
  const [confirmed, setConfirmed] = useState<string | null>(null);
  const check = useQuery({
    queryKey: ["chain", "purchaseCheck", kind, record],
    queryFn: async (): Promise<CheckAnswer> => {
      const id = playerId as string;
      const usdc = client.fetchQuery({ queryKey: queryKeys.chain.usdcBalance(id), queryFn: () => (economy ? economy.usdcBalance(id) : null), staleTime: 0 });
      const reads: Array<Promise<unknown>> =
        kind === "game"
          ? [
              usdc,
              client.fetchQuery({
                queryKey: queryKeys.chain.playerGames(id),
                queryFn: async () => [...(await events.playerGames(id, ["challenge"]))].sort((a, b) => b.startTime - a.startTime),
                staleTime: 0,
              }),
              client.fetchQuery({
                queryKey: queryKeys.chain.activeGame(id),
                queryFn: async () => {
                  const open = (await events.playerGames(id, ["challenge"])).filter((g) => !g.over);
                  const newest = open.sort((a, b) => b.startTime - a.startTime)[0];
                  return newest ? views.game({ mode: newest.mode, gameId: newest.gameId }) : null;
                },
                staleTime: 0,
              }),
            ]
          : [usdc, client.fetchQuery({ queryKey: cobbleKeys.account(id), queryFn: () => cobbleViews(views)?.account(id) ?? null, staleTime: 0 })];
      if (hash === null) {
        // No hash, no receipt: the reads are what the player checks before confirming.
        const failedRead = (await Promise.allSettled(reads)).find((r): r is PromiseRejectedResult => r.status === "rejected");
        if (failedRead) throw failedRead.reason;
        return "timed-out";
      }
      // The receipt decides on its own: a read that failed never hides a purchase that went through or reverted.
      const [receipt, ...settled] = await Promise.allSettled([buyer!.receipt(hash), ...reads]);
      if (receipt.status === "rejected") throw receipt.reason;
      if (receipt.value !== "unknown") return receipt.value;
      const failedRead = settled.find((r): r is PromiseRejectedResult => r.status === "rejected");
      if (failedRead) throw failedRead.reason;
      return receipt.value;
    },
    // Not while this page's own send is pending: its hold is the one written at send, and its answer settles it.
    enabled: unknown !== null && playerId !== null && !sending && (hash === null || buyer !== null),
    retry: false,
    // Every mount checks again (a remount, a reload): the hold never rests on an earlier answer.
    refetchOnMount: "always",
    staleTime: 0,
    gcTime: 0,
  });
  // Another player: none of the last one's resolution or confirm is theirs.
  useEffect(() => {
    setResolved(null);
    setConfirmed(null);
  }, [playerId]);
  // Another record: its re-checks start again.
  useEffect(() => setRechecks(0), [record]);
  const outcome = check.data;
  useEffect(() => {
    if (outcome !== "succeeded" && outcome !== "reverted") return;
    setResolved(outcome);
    clear();
  }, [outcome, clear]);
  // A receipt still unknown is read again, with a bounded backoff; the hold stays meanwhile.
  const settled = !check.isFetching && !check.isError;
  const recheck = hash !== null && settled && outcome === "unknown" && rechecks < recheckMs.length;
  const { refetch } = check;
  useEffect(() => {
    if (!recheck) return;
    const timer = setTimeout(() => {
      setRechecks((n) => n + 1);
      void refetch();
    }, recheckMs[rechecks]);
    return () => clearTimeout(timer);
  }, [recheck, rechecks, refetch]);
  const failed = unknown !== null && check.isError;
  const unresolved = unknown !== null && settled && ((hash !== null && outcome === "unknown" && !recheck) || (hash === null && outcome === "timed-out" && !waiting));
  const released = unknown !== null && confirmed === record;
  const checking = !released && (isPending || (unknown !== null && !failed && !unresolved));
  return {
    unknown,
    /** A send the wallet has not answered yet, under the limit: its prompt may still be open, so no "It did not land". */
    waiting: unknown !== null && waiting,
    held: isPending || (unknown !== null && !released),
    checking,
    failed,
    /** The check has answered and cannot tell: the player reads their balance and games, then confirms or checks again. */
    unresolved: unresolved && !released,
    /** The player confirmed that nothing landed: Pay is offered as Buy again. */
    released,
    checkAgain: () => void refetch(),
    /** The player read their balance and games and found no purchase: Pay is released (the record stays until Buy again). */
    confirmNone: () => unresolved && setConfirmed(record),
    /** Retry is fetching: Dismiss waits for its answer. */
    retrying: failed && check.isFetching,
    /**
     * Dismiss is offered on a failed check, but not while the record `waiting`: a send whose wallet may still answer would
     * be forgotten with its outcome pending, and Pay offered beside its open prompt. Retry only, until the limit passes.
     */
    dismissable: failed && !waiting,
    /** Dismiss: forgets the record after a failed check, only when `dismissable` (the deliberate way out, with its warning); true when it did. */
    dismissFailed: (): boolean => {
      if (!failed || waiting) return false;
      clear();
      return true;
    },
    /** The record could not be written to storage: it holds in this tab only. */
    unsaved,
    retry: () => void refetch(),
    resolved,
    dismiss: () => setResolved(null),
    clear,
  };
}

/** A send's request with the player who sent it: an unknown outcome is recorded under the sender, whoever is connected by then. */
type Sent<R> = R & { playerId: string };

/** The key of a kind's purchases in the mutation cache: what `useSending` looks for. */
const purchaseMutationKey = (kind: PurchaseKind) => ["purchase", kind] as const;

/**
 * Whether a purchase of `kind` sent by `playerId` is still pending, from the mutation cache: a change of player resets the
 * page's mutation, which never ends the send itself, so a player who switches away and back must still find Pay held.
 */
function useSending(kind: PurchaseKind, playerId: string | null): boolean {
  const senders = useMutationState({
    filters: { mutationKey: purchaseMutationKey(kind), status: "pending" },
    select: (mutation) => (mutation.state.variables as { playerId?: string } | undefined)?.playerId ?? null,
  });
  return playerId !== null && senders.some((sender) => sender !== null && addressKey(sender) === addressKey(playerId));
}

/** The query key of the game a send opened for `playerId` and the page has not opened yet (`local`: the browser's state). */
const readyKey = (kind: PurchaseKind, playerId: string) => ["local", "purchaseReady", kind, addressKey(playerId)] as const;

/** Keeps the game a send bought for its sender, however long the player stays away: the entry never expires (as `unknown-purchase.ts`'s). */
function setReady(client: ReturnType<typeof useQueryClient>, kind: PurchaseKind, playerId: string, gameId: number | null): void {
  client.setQueryDefaults(["local", "purchaseReady"], { gcTime: Infinity });
  client.setQueryData(readyKey(kind, playerId), gameId);
}

/**
 * The game bought by a send whose page was gone when it landed (a change of player resets the page's mutation, so its own
 * `onSuccess` never runs): its id until the player opens it (`open`) or buys again (`clear`). Null otherwise.
 */
function useReady(kind: PurchaseKind, playerId: string | null) {
  const client = useQueryClient();
  const { data } = useQuery({ queryKey: readyKey(kind, playerId ?? "0x0"), queryFn: () => null as number | null, enabled: false, initialData: null as number | null, gcTime: Infinity });
  const clear = useCallback(() => playerId !== null && setReady(client, kind, playerId, null), [client, kind, playerId]);
  return { gameId: playerId === null ? null : data, clear };
}

/** A send: when it started (seconds, what the notice counts from) and its identity (`newSendId`), which records compare. */
interface SendMark {
  at: number;
  id: string;
}

/**
 * Records an unknown outcome under the player who sent it, stamped with the send's time and identity, not the outcome's;
 * only over that send's own record, or none (`recordOwnSend`): a late hash never overwrites a newer send's hold.
 */
function recordUnknown(client: ReturnType<typeof useQueryClient>, kind: PurchaseKind, error: Error, playerId: string, sent: SendMark): void {
  if (outcomeUnknown(error)) recordOwnSend(client, playerId, kind, { hash: error.transactionHash!, ...sent });
}

/** A send the wallet did not answer in time: its hash-less hold, written at send, is kept (written again if storage lost it). */
function recordTimedOut(client: ReturnType<typeof useQueryClient>, kind: PurchaseKind, playerId: string, sent: SendMark): void {
  recordOwnSend(client, playerId, kind, { hash: null, ...sent });
}

/**
 * A purchase's send with its hold written when it starts: the hash-less record `{ hash: null, at, id }` under the sender, so a
 * reload, a second tab or a reconnect while the wallet's prompt is open still holds Pay. An answer in time settles it: a
 * receipt that landed or reverted clears it; an unknown outcome replaces it with its hash; a timeout keeps it; a send that
 * sent nothing (refused before sending, declined in the wallet, or the writer busy with an earlier send) puts back the record
 * that was there before, so an earlier send's hold is cleared only once the new send is accepted.
 */
async function heldSend<T>(
  client: ReturnType<typeof useQueryClient>,
  kind: PurchaseKind,
  guard: { current: TimeoutGuard },
  sender: string,
  send: () => Promise<T>,
  onLate: (late: LateAnswer<T>, sent: SendMark) => void,
): Promise<T> {
  const sent: SendMark = { at: nowSeconds(), id: newSendId() };
  // Over any earlier record (one the player released with "It did not land"): put back below if nothing is sent.
  const previous = currentRecord(client, sender, kind);
  writeUnknownPurchase(client, sender, kind, { hash: null, ...sent });
  try {
    const value = await guardedSend(guard, sender, send(), (late) => onLate(late, sent), () => recordTimedOut(client, kind, sender, sent));
    clearTimedOutPurchase(client, sender, kind, sent.id);
    return value;
  } catch (error) {
    const failure = error instanceof Error ? error : new Error(String(error));
    if (failure instanceof PurchaseTimedOutError) throw failure;
    if (outcomeUnknown(failure)) recordUnknown(client, kind, failure, sender, sent);
    // It may have been sent, with no hash: the hash-less hold stays, as for a wallet that never answered.
    else if (maybeSent(failure)) recordTimedOut(client, kind, sender, sent);
    // Sent and reverted: a known outcome, nothing moved.
    else if (failure instanceof WriteError && failure.transactionHash) clearTimedOutPurchase(client, sender, kind, sent.id);
    // Nothing sent (declined, refused before sending, busy): the earlier record comes back.
    else restorePurchase(client, sender, kind, sent.id, previous);
    throw failure;
  }
}

/**
 * The late answer of a send that timed out, into its hold: an unknown outcome with a hash replaces the hash-less record (its
 * receipt is checked from then on); a failure that may come after sending keeps it; any other answer (it landed, or it was
 * refused) releases that send's own record.
 */
function settleTimedOut<T>(client: ReturnType<typeof useQueryClient>, kind: PurchaseKind, playerId: string, sent: SendMark, late: LateAnswer<T>): void {
  if ("error" in late && outcomeUnknown(late.error)) recordUnknown(client, kind, late.error, playerId, sent);
  // A late failure that may come after sending answers nothing: the hold stays.
  else if (!("error" in late && maybeSent(late.error))) clearTimedOutPurchase(client, playerId, kind, sent.id);
}

/** The reads a game purchase touches, read again once it is settled (a refusal may come from a moved price or a pause too). */
function reconcileGame(client: ReturnType<typeof useQueryClient>, error: Error | null, sender: string | undefined): void {
  void client.invalidateQueries({ queryKey: ["chain", "economy"] });
  void client.invalidateQueries({ queryKey: queryKeys.chain.spawnPaused() });
  if (!sender || outcomeUnknown(error)) return;
  void client.invalidateQueries({ queryKey: queryKeys.chain.usdcBalance(sender) });
  void client.invalidateQueries({ queryKey: queryKeys.chain.playerGames(sender) });
  void client.invalidateQueries({ queryKey: queryKeys.chain.activeGame(sender) });
}

/** The reads a pack purchase touches, read again once it is settled. */
function reconcilePack(client: ReturnType<typeof useQueryClient>, error: Error | null, sender: string | undefined): void {
  void client.invalidateQueries({ queryKey: packKeys.packs() });
  void client.invalidateQueries({ queryKey: ["chain", "economy"] });
  if (!sender || outcomeUnknown(error)) return;
  void client.invalidateQueries({ queryKey: cobbleKeys.account(sender) });
  void client.invalidateQueries({ queryKey: queryKeys.chain.usdcBalance(sender) });
}

/**
 * What a late answer needs of the page's mutation: its latest error, `reset`, the sender of its last send, and the sends
 * that timed out and still hold their sender's writer (`hung`: sender to send id).
 */
interface TimeoutGuard {
  error: Error | null;
  reset: () => void;
  sender: string | null;
  hung: Map<string, number>;
}

let sendCounter = 0;

const isBusy = (error: Error | null): boolean => error instanceof WriteError && error.message === "Another write is pending";

/**
 * Clears the page's state when the late answer of send `id` settles it: its own timed-out error, or the busy refusal a Buy
 * again drew from that same send's hold on the writer. Never another send's (a second player's timeout, a newer purchase).
 */
function clearTimedOut(guard: { current: TimeoutGuard }, id: number, sender: string): void {
  const { error, reset, sender: last, hung } = guard.current;
  const own = error instanceof PurchaseTimedOutError && error.sendId === id;
  const busy = isBusy(error) && hung.get(addressKey(sender)) === id && last !== null && addressKey(last) === addressKey(sender);
  if (own || busy) reset();
}

/**
 * A purchase's send under the writer timeout: `onTimeout` when it times out, its late answer given to `onLate` and then
 * clearing what it settles.
 */
function guardedSend<T>(guard: { current: TimeoutGuard }, sender: string, send: Promise<T>, onLate: (late: LateAnswer<T>) => void, onTimeout: () => void): Promise<T> {
  const id = ++sendCounter;
  const key = addressKey(sender);
  return withPurchaseTimeout(send, {
    id,
    onTimeout: () => {
      guard.current.hung.set(key, id);
      onTimeout();
    },
    onLate: (late) => {
      onLate(late);
      if (!("error" in late && (outcomeUnknown(late.error) || maybeSent(late.error)))) clearTimedOut(guard, id, sender);
      if (guard.current.hung.get(key) === id) guard.current.hung.delete(key);
    },
  });
}

/** Keeps `guard` on the mutation as rendered (an effect, not a write during render). */
function useTimeoutGuard(mutation: { error: Error | null; reset: () => void; variables?: { playerId?: string } }, guard: { current: TimeoutGuard }): void {
  useEffect(() => {
    Object.assign(guard.current, { error: mutation.error, reset: mutation.reset, sender: mutation.variables?.playerId ?? guard.current.sender });
  });
}

/**
 * Buys a Challenge game. On its receipt the player's USDC, games and active game are read again; the page opens the new
 * game (`gameId`). An unknown outcome is recorded (`usePurchaseHold`), and its reads are left to the hold's check rather
 * than invalidated here, so an invalidation never cancels the check's own read. `buyer` is null without a signer or an
 * economy: the page asks to connect.
 */
export function usePurchase(playerId: string | null) {
  const buyer = usePurchases();
  const client = useQueryClient();
  const sending = useSending("game", playerId);
  const hold = usePurchaseHold("game", playerId, sending);
  const guard = useRef<TimeoutGuard>({ error: null, reset: () => {}, sender: null, hung: new Map() });
  const mutation = useMutation<WriteResult & { gameId: number }, Error, Sent<PurchaseRequest>>({
    mutationKey: purchaseMutationKey("game"),
    mutationFn: ({ playerId: sender, ...request }) =>
      heldSend(client, "game", guard, sender, () => (buyer ? buyer.purchase(request) : Promise.reject(new Error("Connect to buy"))), (late, sent) => {
        // The wallet answered after the page gave up: as an in-time answer would have gone, and the timeout's hold settles.
        if ("value" in late) setReady(client, "game", sender, late.value.gameId);
        settleTimedOut(client, "game", sender, sent, late);
        reconcileGame(client, "error" in late ? late.error : null, sender);
      }),
    // The game is kept for its sender: a send that lands after a change of player has no page to open it (`ready`).
    onSuccess: ({ gameId }, { playerId: sender }) => setReady(client, "game", sender, gameId),
    onSettled: (_data, error, variables) => reconcileGame(client, error, variables?.playerId),
  });
  useTimeoutGuard(mutation, guard);
  // Another player: the last one's refusal or success is not theirs. The send itself stays pending in the mutation
  // cache, and `sending` keeps the sender's Pay held when they come back.
  const { reset } = mutation;
  useEffect(() => reset(), [playerId, reset]);
  const ready = useReady("game", playerId);
  return { buyer, mutation, hold, sending, ready };
}

/** A pack's receipt into the cache: the Cobbles balance `PackBought` carries. */
export function applyPackBought(client: ReturnType<typeof useQueryClient>, playerId: string, bought: PackBought): void {
  if (addressKey(bought.playerId) !== addressKey(playerId)) return;
  client.setQueryData<CobbleAccount | null>(cobbleKeys.account(playerId), (a) => (a ? { ...a, cobbles: bought.balance } : a));
}

/**
 * Buys a pack of Cobbles. Its receipt's `PackBought` sets the balance in the cache, then the account and the USDC are read
 * again (the reconciling read). An unknown outcome is recorded and held, as a game's (`usePurchaseHold`). `buyer` is null
 * without a signer or an economy.
 */
export function useBuyPack(playerId: string | null) {
  const buyer = usePurchases();
  const client = useQueryClient();
  const sending = useSending("pack", playerId);
  const hold = usePurchaseHold("pack", playerId, sending);
  const guard = useRef<TimeoutGuard>({ error: null, reset: () => {}, sender: null, hung: new Map() });
  const mutation = useMutation<WriteResult & { bought: PackBought }, Error, Sent<PackPurchaseRequest>>({
    mutationKey: purchaseMutationKey("pack"),
    mutationFn: ({ playerId: sender, ...request }) =>
      heldSend(client, "pack", guard, sender, () => (buyer ? buyer.buyPack(request) : Promise.reject(new Error("Connect to buy"))), (late, sent) => {
        if ("value" in late) applyPackBought(client, sender, late.value.bought);
        settleTimedOut(client, "pack", sender, sent, late);
        reconcilePack(client, "error" in late ? late.error : null, sender);
      }),
    onSuccess: ({ bought }, { playerId: sender }) => applyPackBought(client, sender, bought),
    onSettled: (_data, error, variables) => reconcilePack(client, error, variables?.playerId),
  });
  useTimeoutGuard(mutation, guard);
  const { reset } = mutation;
  useEffect(() => reset(), [playerId, reset]);
  return { buyer, mutation, hold, sending };
}

/**
 * A failed purchase as the scene shows it. A price that changed since the confirm, or the pool's quote that moved (before
 * sending, or the swap's `min_out` revert), asks to confirm again; a quote far below the guard rate asks to confirm it; a
 * pause; another write on its way; an outcome the receipt could not tell; anything else is a refusal with the writer's message.
 */
export function purchaseRefusal(error: Error): PurchaseRefusal {
  if (error instanceof PurchasePriceChangedError || error instanceof PackPriceChangedError || (error instanceof PackRefusedError && error.reason === "no-allowance")) {
    return { kind: "moved", message: "The price changed since you confirmed: check the new price and confirm again. Your USDC was not spent." };
  }
  // The swap's `min_out`: the player's price did not move, the pool's quote did.
  if (error instanceof PoolPriceMovedError || error instanceof SwapBelowMinOutError || (error instanceof PackRefusedError && error.reason === "price-moved")) {
    return { kind: "quote-moved", message: "The pool's quote moved: confirm again. Your USDC was not spent." };
  }
  // The writer's serialisation: one write of the account at a time.
  if (error instanceof WriteError && error.message === "Another write is pending") {
    return { kind: "busy", message: "Wait for your other transaction, then confirm again." };
  }
  // The player declined the wallet's prompt (every paid write prompts, P-65): nothing was sent, no hold.
  if (error instanceof WalletRejectedError) return { kind: "refused", message: error.message };
  if (error instanceof PoolQuoteBelowFloorError) {
    return { kind: "low-quote", message: "The pool quotes far less PAVED than the guard rate for this purchase. Buy anyway, or try later." };
  }
  if (error instanceof SpawnPausedError) return { kind: "paused", message: error.message };
  if (error instanceof PurchaseTimedOutError) return { kind: "unknown", message: error.message };
  if (maybeSent(error)) {
    return { kind: "unknown", message: "Your wallet lost track of the purchase while sending it: it may still go through. Check your balance before buying again." };
  }
  if (error instanceof PurchaseOutcomeUnknownError || error instanceof PackOutcomeUnknownError) return { kind: "unknown", message: error.message };
  return { kind: "refused", message: error.message };
}
