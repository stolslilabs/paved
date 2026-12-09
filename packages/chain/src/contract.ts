import { shortString } from "starknet";
import type { Codecs, ContractName } from "./abis";
import type { Decoded, DecodedEvent, Encodable } from "./codec";
import type { Deployment } from "./deployment";
import { ViewError, toViewError, type CallProvider } from "./views";
import { withVrfRequest } from "./vrf";
import { WriteError, type Call, type PavedWriter, type WriteResult } from "./writer";

// The layout every contract module of the client follows since #1329 (`docs/architecture/chain-conventions.md`): one module
// per contract (`trial.ts`, `tournament.ts`, `guild.ts`, `voyage.ts`, `masterpiece.ts`, `colossus.ts`), each with
//
// - its views' shapes, decoded from the ABI's structs into plain numbers, booleans and hex strings (no `Decoded` leaks out);
// - a `<Contract>Views` class on `ContractReader`: one method per view, `not-configured` when the deployment has no address;
// - a `<Contract>Writes` class on `ContractWriter`: one method per write, sent through the account's `PavedWriter` (one write
//   at a time, the receipt awaited, its events decoded with the contract's ABI), a drawing write with the VRF provider's
//   request first (its salt read from the contract's own salt view inside the serialised send);
// - its refusals: the contract's revert reasons mapped to one `RefusedError` with a reason code, the rest left a `WriteError`;
// - its receipt readers (`...Of(events)`): what a write did, from its events.
//
// `village.ts`, `matchmaker.ts` and `arena.ts` (v1) predate this layout; the village (#742) and the attack (#743) follow it.

/** The reads of one contract of the deployment: each view encoded and decoded with its ABI. */
export class ContractReader {
  constructor(
    readonly name: ContractName,
    protected readonly provider: CallProvider,
    protected readonly deployment: Deployment,
    protected readonly codecs: Codecs,
  ) {}

  /** The contract's address; an empty string where the deployment has none. */
  get address(): string {
    return this.deployment.addresses[this.name];
  }

  /** Whether the deployment names the contract: without it every read is refused `not-configured`. */
  get configured(): boolean {
    return this.address !== "";
  }

  /** Calls the view `entrypoint` and decodes its first output; a failure is a typed `ViewError`. */
  async read(entrypoint: string, args: Encodable[] = []): Promise<Decoded> {
    const contractAddress = this.address;
    if (!contractAddress) throw new ViewError("not-configured", `${this.name} address is not configured`);
    const codec = this.codecs[this.name];
    try {
      const felts = await this.provider.callContract({ contractAddress, entrypoint, calldata: codec.encodeCall(entrypoint, args) });
      return codec.decodeResult(entrypoint, felts);
    } catch (error) {
      throw toViewError(error);
    }
  }
}

/** A refused write of an event's contract: `reason` is the client's code for the contract's revert reason. */
export class RefusedError<R extends string = string> extends WriteError {
  constructor(
    readonly contract: ContractName,
    readonly reason: R,
    message: string,
    transactionHash?: string,
  ) {
    super(message, transactionHash, transactionHash !== undefined);
    this.name = "RefusedError";
  }
}

/** A contract's revert reasons by their client code, and the text the player reads for each. */
export type Refusals<R extends string> = Record<R, { revert: string; text: string }>;

/** Whether an error's text holds `revert`, as text or as the hex of its short string (a node gives either). */
export function holdsRevert(text: string, revert: string): boolean {
  if (text.includes(revert)) return true;
  if (revert.length > 31) return false;
  return text.toLowerCase().includes(shortString.encodeShortString(revert).slice(2).toLowerCase());
}

/** The typed refusal of `error` when its revert is one of `refusals`, else `error` itself. */
export function refusalOf<R extends string>(contract: ContractName, refusals: Refusals<R>, error: unknown): unknown {
  if (!(error instanceof WriteError) || error instanceof RefusedError) return error;
  for (const [reason, { revert, text }] of Object.entries(refusals) as [R, { revert: string; text: string }][]) {
    if (holdsRevert(error.message, revert)) return new RefusedError(contract, reason, text, error.transactionHash);
  }
  return error;
}

/** The writes of one contract, sent by one account's `PavedWriter`. */
export class ContractWriter<R extends string = never> extends ContractReader {
  constructor(
    name: ContractName,
    provider: CallProvider,
    deployment: Deployment,
    codecs: Codecs,
    protected readonly writer: Pick<PavedWriter, "address" | "sendCalls">,
    private readonly refusals: Refusals<R> | null = null,
  ) {
    super(name, provider, deployment, codecs);
  }

  /** The account that signs. */
  get player(): string {
    return this.writer.address;
  }

  /** The call of `entrypoint` with its calldata encoded from the ABI. */
  call(entrypoint: string, args: Encodable[] = []): Call {
    return { contractAddress: this.address, entrypoint, calldata: this.codecs[this.name].encodeCall(entrypoint, args) };
  }

  /**
   * Sends the calls `build` makes, inside the writer's serialisation (its reads run after any earlier write landed). `salt`,
   * when given, reads the salt of the write's draw (null: this one draws nothing): the VRF provider's request goes first (none
   * on a network without a provider). Without the contract's address nothing is sent. A revert of `refusals` is a
   * `RefusedError`.
   */
  protected send(build: () => Call[] | Promise<Call[]>, salt?: () => Promise<string | null>): Promise<WriteResult> {
    if (!this.address) return Promise.reject(new WriteError(`No ${this.name} contract in this deployment: nothing was sent`));
    const provider = this.deployment.vrfProvider;
    return this.writer
      .sendCalls(async () => {
        let calls: Call[];
        try {
          calls = await build();
        } catch (error) {
          throw error instanceof WriteError ? error : new WriteError(error instanceof Error ? error.message : String(error));
        }
        if (salt && provider) {
          let value: string | null;
          try {
            value = await salt();
          } catch (error) {
            throw new WriteError(`Cannot read the draw: ${error instanceof Error ? error.message : String(error)}. Nothing was sent.`);
          }
          if (value !== null) calls = withVrfRequest(calls, { provider, consumer: this.address, salt: value });
        }
        return { calls, events: this.name };
      })
      .catch((error: unknown) => {
        throw this.refusals ? refusalOf(this.name, this.refusals, error) : error;
      });
  }
}

/** The first event named `name` of a receipt, or null. */
export const eventOf = (events: readonly DecodedEvent[], name: string): DecodedEvent | null => events.find((e) => e.name === name) ?? null;

/** Every event named `name` of a receipt. */
export const eventsOf = (events: readonly DecodedEvent[], name: string): DecodedEvent[] => events.filter((e) => e.name === name);

/** A decoded integer as a number (0 when absent). */
export const int = (value: Decoded | undefined): number => Number(value ?? 0);

/** A decoded integer as a bigint (0 when absent): bitmaps and felts. */
export const big = (value: Decoded | undefined): bigint => BigInt((value as string | number | bigint | undefined) ?? 0);

/** A decoded felt or address as its 0x-hex. */
export const hex = (value: Decoded | undefined): string => (value === undefined ? "0x0" : `0x${big(value).toString(16)}`);

/** A decoded struct. */
export const struct = (value: Decoded): Record<string, Decoded> => value as Record<string, Decoded>;

/** A decoded tuple or array. */
export const list = (value: Decoded): Decoded[] => value as Decoded[];

/**
 * The calendar of the weekly events (`Schedulable`, #1183): `kind`'s period, phase, day in the period and whether it is open at
 * `now`, as `clock_at` gives them. The kinds are `schedule::clock`'s.
 */
export interface Clock {
  period: number;
  phase: number;
  day: number;
  open: boolean;
}

/** `schedule::clock`'s kinds (not `Trial`'s context kinds). */
export const SCHEDULE_KIND = { joust: 1, tournament: 2, expedition: 3, masterpiece: 4, colossus: 5 } as const;

/** Reads `clock_at(kind, now)` of a contract that holds the kind's calendar. */
export async function clockAt(reader: ContractReader, kind: number, now: number): Promise<Clock> {
  const [period, phase, day, open] = list(await reader.read("clock_at", [kind, now]));
  return { period: int(period), phase: int(phase), day: int(day), open: open === true };
}
