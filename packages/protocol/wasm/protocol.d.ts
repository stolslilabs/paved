/* tslint:disable */
/* eslint-disable */

/**
 * Whether a revealed text and franking key give a message's commitment (a moderator's check of a report).
 */
export function checkCommitment(text: string, franking_key: Uint8Array | number[], conversation: string, sender: string, at: number, expected: Uint8Array | number[]): boolean;

/**
 * A private conversation's key (32 bytes), from my secret key and their public key, each with its version.
 */
export function conversationKey(conversation: string, me: string, secret: Uint8Array | number[], version: number, theirs: Uint8Array | number[], their_version: number): Uint8Array;

/**
 * An epoch's key commitment (32 bytes).
 */
export function epochKeyCommitment(epoch_key: Uint8Array | number[], conversation: string, epoch: number): Uint8Array;

/**
 * The key a guild's messages are sealed with in an epoch, from the epoch's key.
 */
export function guildMessageKey(epoch_key: Uint8Array | number[], conversation: string, epoch: number): Uint8Array;

/**
 * The secret key of a labelled pair (`KeyPair::labelled`): for a fixture or the mock's players only.
 */
export function labelledSecret(label: string, version: number): Uint8Array;

/**
 * Whether `me` is the first player of a private conversation's id (its keys and versions come in that order).
 */
export function mineFirst(conversation: string, me: string): boolean;

/**
 * Opens a sealed message: its franking key (32 bytes), then its text in UTF-8; `Unreadable` when it does not open.
 */
export function open(key: Uint8Array | number[], conversation: string, sender: string, guild: boolean, first: number, second: number, at: number, counter: number, reply_to: string | null | undefined, nonce: Uint8Array | number[], ciphertext: Uint8Array | number[], commitment: Uint8Array | number[]): Uint8Array;

/**
 * An epoch's key as a member opens it with their key pair of the wrap's version, checked against the epoch's key
 * commitment; `Unreadable` or `Commitment` when it does not open.
 */
export function openEpochKey(enc: Uint8Array | number[], ciphertext: Uint8Array | number[], conversation: string, epoch: number, member: string, secret: Uint8Array | number[], version: number, commitment: Uint8Array | number[]): Uint8Array;

/**
 * The public key (32 bytes) of a 32-byte secret key.
 */
export function publicKey(secret: Uint8Array | number[]): Uint8Array;

/**
 * The safety code of two public keys (`e2e::safety_code`): 20 digits in 4 groups of 5.
 */
export function safetyCode(a: Uint8Array | number[], b: Uint8Array | number[]): string;

/**
 * Seals a text under a header with 56 random bytes (the franking key, then the nonce): the nonce (24 bytes), the
 * commitment (32), then the ciphertext.
 */
export function seal(key: Uint8Array | number[], conversation: string, sender: string, guild: boolean, first: number, second: number, at: number, counter: number, reply_to: string | null | undefined, text: string, random: Uint8Array | number[]): Uint8Array;

/**
 * An epoch's key wrapped for a member's public key with 32 random bytes: HPKE's `enc` (32 bytes), then the ciphertext.
 */
export function wrapKey(epoch_key: Uint8Array | number[], conversation: string, epoch: number, member: string, recipient: Uint8Array | number[], version: number, random: Uint8Array | number[]): Uint8Array;

export type InitInput = RequestInfo | URL | Response | BufferSource | WebAssembly.Module;

export interface InitOutput {
    readonly memory: WebAssembly.Memory;
    readonly checkCommitment: (a: number, b: number, c: number, d: number, e: number, f: number, g: number, h: number, i: number, j: number, k: number) => [number, number, number];
    readonly conversationKey: (a: number, b: number, c: number, d: number, e: number, f: number, g: number, h: number, i: number, j: number) => [number, number, number, number];
    readonly epochKeyCommitment: (a: number, b: number, c: number, d: number, e: number) => [number, number, number, number];
    readonly guildMessageKey: (a: number, b: number, c: number, d: number, e: number) => [number, number, number, number];
    readonly labelledSecret: (a: number, b: number, c: number) => [number, number, number, number];
    readonly mineFirst: (a: number, b: number, c: number, d: number) => [number, number, number];
    readonly open: (a: number, b: number, c: number, d: number, e: number, f: number, g: number, h: number, i: number, j: number, k: number, l: number, m: number, n: number, o: number, p: number, q: number, r: number, s: number) => [number, number, number, number];
    readonly openEpochKey: (a: number, b: number, c: number, d: number, e: number, f: number, g: number, h: number, i: number, j: number, k: number, l: number, m: number, n: number) => [number, number, number, number];
    readonly publicKey: (a: number, b: number) => [number, number, number, number];
    readonly safetyCode: (a: number, b: number, c: number, d: number) => [number, number, number, number];
    readonly seal: (a: number, b: number, c: number, d: number, e: number, f: number, g: number, h: number, i: number, j: number, k: number, l: number, m: number, n: number, o: number, p: number, q: number) => [number, number, number, number];
    readonly wrapKey: (a: number, b: number, c: number, d: number, e: number, f: number, g: number, h: number, i: number, j: number, k: number, l: number) => [number, number, number, number];
    readonly __wbindgen_externrefs: WebAssembly.Table;
    readonly __wbindgen_malloc: (a: number, b: number) => number;
    readonly __wbindgen_realloc: (a: number, b: number, c: number, d: number) => number;
    readonly __wbindgen_free: (a: number, b: number, c: number) => void;
    readonly __externref_table_dealloc: (a: number) => void;
    readonly __wbindgen_start: () => void;
}

export type SyncInitInput = BufferSource | WebAssembly.Module;

/**
 * Instantiates the given `module`, which can either be bytes or
 * a precompiled `WebAssembly.Module`.
 *
 * @param {{ module: SyncInitInput }} module - Passing `SyncInitInput` directly is deprecated.
 *
 * @returns {InitOutput}
 */
export function initSync(module: { module: SyncInitInput } | SyncInitInput): InitOutput;

/**
 * If `module_or_path` is {RequestInfo} or {URL}, makes a request and
 * for everything else, calls `WebAssembly.instantiate` directly.
 *
 * @param {{ module_or_path: InitInput | Promise<InitInput> }} module_or_path - Passing `InitInput` directly is deprecated.
 *
 * @returns {Promise<InitOutput>}
 */
export default function __wbg_init (module_or_path?: { module_or_path: InitInput | Promise<InitInput> } | InitInput | Promise<InitInput>): Promise<InitOutput>;
