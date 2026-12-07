/**
 * The accounts' key history on a local starknet-devnet 0.10 (#1230 part 3c): the node's own account class (OpenZeppelin's,
 * the class of its predeployed accounts) is deployed for two fresh accounts, one before `scripts/deploy.sh devnet` deploys
 * the game and one after; the deployment file the Rust indexer reads gets `"key_history": true`. Each account then
 * rotates its key with `set_public_key` (the new key signs OpenZeppelin's `accept_ownership` message), one back to its
 * first key, and the last rotation's block is replaced. After each step the indexer's `/v1/accounts/{address}/keys` must
 * equal the history rebuilt from the receipts' `OwnerAdded` and `OwnerRemoved` of that account, at their blocks, and its
 * `current` the account's `get_public_key`. Then a second indexer rebuilds from the chain and answers the same. The run
 * prints what the filter with no address costs (the cost part 3 left to this run).
 *
 * Runs only with PAVED_DEVNET=1 (`bun run test:devnet`), after `cargo build -p paved-services` in services/; the same
 * prerequisites as the other scenarios, and one Cairo build at a time (the deploy builds the contracts through the shim).
 */
import { type ChildProcess, spawn } from "node:child_process";
import { closeSync, mkdtempSync, openSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { Account, ec, hash, RpcProvider, stark } from "starknet";
import { afterAll, beforeAll, describe, expect, test } from "vitest";
import type { AccountKey, AccountKeysAnswer, HeadAnswer } from "../../../chain/src/wire.ts";
import { padded } from "../../src/events.ts";
import { BIN } from "../rust/paths.ts";
import { deploy, type Node, type Player, players, ROOT, type Receipt, rpc, startNode, writtenFile } from "./devnet.ts";

const enabled = process.env.PAVED_DEVNET === "1";
const NODE_PORT = Number(process.env.DEVNET_KEYS_PORT || 5084);
const API = [8810, 8811] as const;
const COMMITTED = resolve(ROOT, "contracts/deployments/devnet.json");
const ADDED = BigInt(hash.getSelectorFromName("OwnerAdded"));
const REMOVED = BigInt(hash.getSelectorFromName("OwnerRemoved"));
/** OpenZeppelin's `assert_valid_new_owner`: Poseidon of 'StarkNet Message', 'accept_ownership', the account, its key. */
const STARKNET_MESSAGE = BigInt(`0x${Buffer.from("StarkNet Message").toString("hex")}`);
const ACCEPT_OWNERSHIP = BigInt(`0x${Buffer.from("accept_ownership").toString("hex")}`);

/** A fresh account of the node's class: its address, its signer and its keys by private key. */
interface Wallet {
  address: string;
  account: Account;
  privateKey: string;
}

describe.skipIf(!enabled)("devnet key history", () => {
  let node: Node;
  let work: string;
  let committed: string;
  let owner: Player;
  let classHash: string;
  const indexers: ChildProcess[] = [];
  /** Every key event of every account the test made, as the receipts give them. */
  const events: { account: bigint; key: string; added: boolean; block: number }[] = [];
  const provider = () => new RpcProvider({ nodeUrl: node.url });
  const keep = (receipt: Receipt) => {
    for (const e of receipt.events) {
      const selector = BigInt(e.keys[0]!);
      if (selector !== ADDED && selector !== REMOVED) continue;
      events.push({ account: BigInt(e.from_address), key: padded(e.keys[1]!), added: selector === ADDED, block: receipt.block_number });
    }
    return receipt;
  };
  const receipt = async (txHash: string) => {
    await provider().waitForTransaction(txHash);
    return keep((await rpc(node.url, "starknet_getTransactionReceipt", [txHash])) as Receipt);
  };
  /** Deploys an account of the node's class (through the UDC, from the owner) and funds it to send its own rotations. */
  const wallet = async (): Promise<Wallet> => {
    const privateKey = stark.randomAddress();
    const done = await owner.account.deployContract({ classHash, constructorCalldata: [ec.starkCurve.getStarkKey(privateKey)] }, { tip: 0n });
    await receipt(done.transaction_hash);
    await rpc(node.url, "devnet_mint", { address: done.contract_address, amount: 1e21, unit: "FRI" });
    return { address: done.contract_address, account: new Account({ provider: provider(), address: done.contract_address, signer: privateKey }), privateKey };
  };
  /** `set_public_key` to `next`'s public key, signed by `next` over the account and its current key. */
  const rotate = async (w: Wallet, next: string) => {
    const current = await publicKey(w);
    const message = hash.computePoseidonHashOnElements([STARKNET_MESSAGE, ACCEPT_OWNERSHIP, BigInt(w.address), current]);
    const signature = ec.starkCurve.sign(message, next);
    const { transaction_hash } = await w.account.execute(
      { contractAddress: w.address, entrypoint: "set_public_key", calldata: [ec.starkCurve.getStarkKey(next), 2, signature.r, signature.s] },
      { tip: 0n },
    );
    const done = await receipt(transaction_hash);
    signWith(w, next);
    return done.block_number;
  };
  const signWith = (w: Wallet, privateKey: string) => {
    w.privateKey = privateKey;
    w.account = new Account({ provider: provider(), address: w.address, signer: privateKey });
  };
  const publicKey = async (w: { address: string }) => (await owner.call(w.address, "get_public_key"))[0]!;
  /** The history of `address` rebuilt from the receipts at blocks up to `head`: each removal closes that key's open range. */
  const history = (address: string, head: number): AccountKey[] => {
    const keys: AccountKey[] = [];
    for (const e of events.filter((e) => e.account === BigInt(address) && e.block <= head)) {
      if (e.added) keys.push({ key: e.key, added_block: e.block, removed_block: null });
      else {
        const open = keys.filter((k) => k.key === e.key && k.removed_block === null).at(-1);
        if (open) open.removed_block = e.block;
      }
    }
    return keys;
  };
  const get = async <T>(port: number, path: string): Promise<T | number> => {
    const response = await fetch(`http://127.0.0.1:${port}${path}`);
    return response.ok ? ((await response.json()) as T) : response.status;
  };
  /** The indexer's head once it serves the node's tip (its number and its hash: a replaced block keeps its number). */
  const caught = async (port: number) => {
    const deadline = Date.now() + 120_000;
    for (;;) {
      const tip = await rpc(node.url, "starknet_blockHashAndNumber");
      const head = await get<HeadAnswer>(port, "/v1/head").catch(() => undefined);
      if (typeof head === "object" && head.status === "ok" && head.head.number === tip.block_number && BigInt(head.head.hash) === BigInt(tip.block_hash)) {
        return head;
      }
      if (Date.now() > deadline) throw new Error(`the indexer on ${port} did not reach block ${tip.block_number}: ${JSON.stringify(head)}`);
      await new Promise((r) => setTimeout(r, 150));
    }
  };
  const keys = async (port: number, address: string) => {
    const answer = await get<AccountKeysAnswer>(port, `/v1/accounts/${padded(address)}/keys`);
    if (typeof answer === "number") throw new Error(`keys of ${address}: ${answer}`);
    return answer;
  };
  /** Each account's answer against the receipts and `get_public_key`, at the served block. */
  const same = async (wallets: Wallet[], port: number = API[0]) => {
    const head = await caught(port);
    const answers: AccountKeysAnswer[] = [];
    for (const w of wallets) {
      const answer = await keys(port, w.address);
      expect(answer.head.number).toBe(head.head.number);
      expect(answer.account).toBe(padded(w.address));
      expect(answer.keys, `keys of ${w.address}`).toEqual(history(w.address, head.head.number));
      expect(answer.current, `current key of ${w.address}`).toBe(padded(await publicKey(w)));
      answers.push(answer);
    }
    return answers;
  };
  const startIndexer = (name: string, port: number) => {
    const log = openSync(join(work, `${name}.log`), "a");
    const flags = ["--role", "indexer", "--host", "127.0.0.1", "--port", String(port), "--deployment", join(work, "devnet.json")];
    indexers.push(spawn(BIN, [...flags, "--db", join(work, `${name}.db`), "--poll", "200", "--rate", "0", "--no-names"], { stdio: ["ignore", log, log] }));
    closeSync(log);
  };

  let early: Wallet;
  let late: Wallet;
  let deployedBlock: number;

  beforeAll(async () => {
    work = mkdtempSync(join(tmpdir(), "paved-devnet-keys-"));
    committed = readFileSync(COMMITTED, "utf8");
    node = await startNode(NODE_PORT, 42, true); // archive: devnet_abortBlocks
    [owner] = (await players(node.url, 1)) as [Player];
    classHash = await rpc(node.url, "starknet_getClassHashAt", { block_id: "latest", contract_address: owner.address });
    early = await wallet(); // before the game: its first key is older than deployed_block
    let written: string | null = null;
    try {
      process.env.PAVED_DEPLOY_UNMERGED ??= "1"; // a pull request's sources
      written = writtenFile(deploy(node.url));
    } finally {
      writeFileSync(join(work, "devnet.json"), readFileSync(written ?? COMMITTED, "utf8"));
      writeFileSync(COMMITTED, committed);
    }
    const deployment = JSON.parse(readFileSync(join(work, "devnet.json"), "utf8"));
    deployedBlock = deployment.deployed_block;
    writeFileSync(join(work, "devnet.json"), JSON.stringify({ ...deployment, key_history: true }, null, 2));
    startIndexer("a", API[0]);
  }, 3_000_000); // the deploy builds and declares every class

  afterAll(() => {
    for (const indexer of indexers) indexer.kill("SIGTERM");
    node?.stop();
    if (committed !== undefined) writeFileSync(COMMITTED, committed);
    if (work) rmSync(work, { recursive: true, force: true });
  });

  test("two accounts' rotations, one back to its first key, and a replaced block: every answer equals the receipts and get_public_key", async () => {
    const [created] = history(early.address, Number.MAX_SAFE_INTEGER);
    expect(created!.added_block).toBeLessThan(deployedBlock); // the account is older than the game
    late = await wallet();
    await same([early, late]);

    // A predeployed account has no key event (the node writes it into its genesis state): no key, not a 404.
    const genesis = await keys(API[0], owner.address);
    expect({ current: genesis.current, keys: genesis.keys }).toEqual({ current: null, keys: [] });
    expect(await get(API[0], "/v1/accounts/0x12/keys")).toBe(400);

    const firstKey = early.privateKey;
    const one = await rotate(early, stark.randomAddress());
    await rotate(late, stark.randomAddress());
    await same([early, late]);

    // Back to the first key: a new range for it, the first one stays closed.
    const secondKey = early.privateKey;
    const back = await rotate(early, firstKey);
    const [again] = await same([early, late]);
    expect(again!.keys.map((k) => [k.added_block, k.removed_block])).toEqual([[created!.added_block, one], [one, back], [back, null]]);
    expect(again!.keys[2]!.key).toBe(again!.keys[0]!.key);

    // That block is replaced by one where the account rotates elsewhere: the first key's new range is gone.
    await rpc(node.url, "devnet_abortBlocks", { starting_block_id: { block_number: back } });
    events.splice(0, events.length, ...events.filter((e) => e.block < back));
    signWith(early, secondKey);
    expect(padded(await publicKey(early))).toBe(again!.keys[1]!.key);
    const replaced = await rotate(early, stark.randomAddress());
    expect(replaced).toBe(back);
    const [after] = await same([early, late]);
    expect(after!.keys.map((k) => [k.added_block, k.removed_block])).toEqual([[created!.added_block, one], [one, back], [back, null]]);
    expect(after!.keys[2]!.key).not.toBe(after!.keys[0]!.key);
  });

  test("an indexer rebuilt from block 0 answers what the one that followed answers; the filter with no address, measured", async () => {
    const followed = await same([early, late]);
    const started = Date.now();
    startIndexer("b", API[1]);
    const rebuilt = await same([early, late], API[1]);
    const catchUp = Date.now() - started;
    expect(rebuilt).toEqual(followed);
    expect(await keys(API[1], owner.address)).toEqual(await keys(API[0], owner.address));

    // What the indexer's `accounts` source asks the node: every OwnerAdded and OwnerRemoved from block 0, no address.
    const tip = (await rpc(node.url, "starknet_blockNumber")) as number;
    const filter = { from_block: { block_number: 0 }, to_block: { block_number: tip }, keys: [[`0x${ADDED.toString(16)}`, `0x${REMOVED.toString(16)}`]], chunk_size: 1000 };
    const asked = Date.now();
    const page = (await rpc(node.url, "starknet_getEvents", { filter })) as { events: { from_address: string }[]; continuation_token?: string };
    const elapsed = Date.now() - asked;
    expect(page.continuation_token).toBeUndefined();
    expect(page.events).toHaveLength(events.length);
    console.log(
      `key history on devnet: ${tip + 1} blocks (game deployed at ${deployedBlock}), ${page.events.length} key events of ` +
        `${new Set(page.events.map((e) => BigInt(e.from_address))).size} accounts; starknet_getEvents with no address from block 0: ` +
        `accepted, one page, ${elapsed} ms; a second indexer rebuilt from block 0 caught up in ${catchUp} ms`,
    );
  });
});
