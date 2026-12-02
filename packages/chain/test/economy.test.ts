/** The economy client (P8) on the committed ABIs (E1 to E3) and the fake: `docs/architecture/client-economy.md`. */
import { describe, expect, test, vi } from "vitest";
import { hash, shortString } from "starknet";
import { ABIS, createCodecs, createEconomyCodecs, ECONOMY_ABIS } from "../src/abis";
import { AbiCodec, camelCase, type Abi } from "../src/codec";
import { resolveDeployment, type DeploymentFile } from "../src/deployment";
import { PavedClient, type PavedRpc } from "../src/paved-client";
import { FakeGameViews, ViewError } from "../src/views";
import { packReferrer } from "../src/packs";
import { paidReferrer } from "../src/economy/writer";
import { SendUnconfirmedError, WalletRejectedError, WriteError, isWalletRejection, refusedBeforeSending } from "../src/writer";
import {
  ECONOMY_VIEW_FIELDS,
  PurchaseOutcomeUnknownError,
  PurchasePriceChangedError,
  RefusedReferrerError,
  RouterNotPinnedError,
  referrerOf,
  refusedReferrer,
  RpcEconomyViews,
  STAKES,
  VaultAllowanceError,
  VaultAmountChangedError,
  VaultOverMaxWithdrawError,
  VaultZeroSharesError,
  boostBps,
  createEconomyClient,
  DEFAULT_SLIPPAGE_BPS,
  MAX_SLIPPAGE_BPS,
  POOL_CANNOT_FILL,
  POOL_QUOTE_UNAVAILABLE,
  POOL_QUOTE_CONFIRMED,
  PoolCannotFillError,
  EconomyPoolQuoter,
  SettleNotRecordedError,
  SettleTooEarlyError,
  SettleUnknownGameError,
  SpawnPausedError,
  SwapBelowMinOutError,
  expiresAt,
  minOutFor,
  settlesAfter,
  formatBps,
  formatUnits,
  parseUnits,
  priceOf,
  referralOf,
  resolveEconomyDeployment,
} from "../src/economy";
import { FAKE_CHAIN_ID, FAKE_ROUTER, FAKE_ROUTER_FILE, FAKE_UNIT, FakeEconomy, FakePoolQuoter, fakeTerms } from "../src/testing";
import economyAbi from "../../../contracts/abis/Economy.json";
import devnetFile from "../../../contracts/deployments/devnet.json";

const ADDR = { Challenge: "0x2", Account: "0x3", Token: "0x4" };
const ECON = { economy: "0x10", pavedToken: "0x11", vault: "0x12", usdc: "0x13" };
const PLAYER = "0x5";
const REFERRER = "0x77";
const base = resolveDeployment({ network: "devnet", file: FAKE_ROUTER_FILE, env: { rpcUrl: "http://x", addresses: ADDR } });
const economyDeployment = resolveEconomyDeployment({ base, file: FAKE_ROUTER_FILE, env: ECON });
const DAY = 20_000;

const spawnedEvent = (gameId: number) => ({
  from_address: ADDR.Challenge,
  keys: [hash.getSelectorFromName("GameSpawned"), `0x${gameId.toString(16)}`, "0x9"],
  data: ["0x1", `0x${DAY.toString(16)}`, "0x1", "0x0"],
});

function setup(options: { receiptEvents?: unknown[]; now?: number; execute?: () => Promise<{ transaction_hash: string }>; wait?: () => Promise<unknown>; pool?: FakePoolQuoter | null; addresses?: Record<string, string> } = {}) {
  const economy = new FakeEconomy();
  const gameViews = new FakeGameViews();
  gameViews.price = { token: ECON.usdc, amount: FAKE_UNIT };
  const rpc = {
    callContract: async () => [],
    getChainId: async () => FAKE_CHAIN_ID,
    getEvents: async () => ({ events: [] }),
    waitForTransaction: options.wait ?? (async () => ({ execution_status: "SUCCEEDED", events: options.receiptEvents ?? [spawnedEvent(9)] })),
  } as unknown as PavedRpc;
  const execute = vi.fn(options.execute ?? (async () => ({ transaction_hash: "0x1" })));
  // A base deployment of other addresses (one without Account: it is optional there).
  const gameBase = options.addresses ? resolveDeployment({ network: "devnet", file: FAKE_ROUTER_FILE, env: { rpcUrl: "http://x", addresses: options.addresses } }) : base;
  const client = new PavedClient(gameBase, rpc, createCodecs(), gameViews);
  const writer = client.writer({ address: PLAYER, execute });
  const pool = options.pool === undefined ? new FakePoolQuoter() : options.pool;
  const econ = createEconomyClient(options.addresses ? resolveEconomyDeployment({ base: gameBase, file: FAKE_ROUTER_FILE, env: ECON }) : economyDeployment, client, economy, pool)!;
  const econWriter = econ.writer(writer, { now: () => options.now ?? settlesAfter(DAY) });
  const sent = () => (execute.mock.calls as unknown as Array<[Array<{ contractAddress: string; entrypoint: string; calldata: string[] }>]>).map((c) => c[0]);
  return { economy, gameViews, execute, writer, econWriter, sent, pool };
}

describe("ABIs: all committed (Economy E2, paid spawn E3; USDC is the ERC20 of Token.json)", () => {
  test("Economy is the committed Economy.json, and the view field lists match it", () => {
    expect(ECONOMY_ABIS.Economy).toBe(economyAbi);
    const codec = new AbiCodec(economyAbi as Abi);
    for (const [struct, fields] of Object.entries(ECONOMY_VIEW_FIELDS)) {
      expect(codec.structFields(struct)).toEqual(fields);
      // Same member names, in order, straight from the JSON (not through the codec).
      const entry = (economyAbi as Abi).find((e) => e.type === "struct" && e.name === struct);
      expect(entry?.members?.map((m) => camelCase(m.name))).toEqual(fields);
    }
  });

  test("E2's changes from the stub: Recorded.expired, terms().time/expired, quote_swap, no in_day", () => {
    const codec = new AbiCodec(economyAbi as Abi);
    const recorded = codec.decodeEvent({ keys: [hash.getSelectorFromName("Recorded"), "0x7"], data: ["0xfa0", "0x1"] });
    expect(recorded?.fields).toEqual({ gameId: 7, score: 4000, expired: true });
    expect(codec.hasFunction("quote_swap")).toBe(true);
    expect(codec.encodeCall("record", [7, 4000])).toEqual(["0x7", "0xfa0"]);
  });

  test("the paid spawn is E3's, on the real committed Challenge ABI: spawn(stake, referrer, min_out)", () => {
    const spawnOf = (abi: Abi) => abi.flatMap((e) => e.items ?? []).find((i) => i.name === "spawn");
    expect(spawnOf(ECONOMY_ABIS.Challenge)?.inputs?.map((i) => `${i.name}: ${i.type}`)).toEqual([
      "stake: core::integer::u8",
      "referrer: core::starknet::contract_address::ContractAddress",
      "min_out: core::integer::u256",
    ]);
    expect(ECONOMY_ABIS.Challenge).toBe(ABIS.Challenge);
    const codecs = createEconomyCodecs();
    expect(codecs.Challenge.encodeCall("spawn", [3, "0x0", 5n])).toEqual(["0x3", "0x0", "0x5", "0x0"]);
    for (const f of ["approve", "balance_of", "allowance"]) expect(codecs.USDC.hasFunction(f)).toBe(true);
  });

  test("PavedToken and Vault are CORE's real ABIs (E1)", () => {
    const codecs = createEconomyCodecs();
    // vPAVED (P-56): the ERC4626 entry points and views the client calls, the exit fee; its USDC reward (D-31), as Nums.
    for (const f of ["deposit", "withdraw", "redeem", "balance_of", "convert_to_assets", "max_withdraw", "preview_deposit", "preview_withdraw", "preview_redeem", "total_assets", "total_supply", "exit_fee"]) {
      expect(codecs.Vault.hasFunction(f), f).toBe(true);
    }
    for (const f of ["claim", "claimable_of", "claimed_of", "earned_of", "is_paused", "is_open"]) expect(codecs.Vault.hasFunction(f), f).toBe(true);
    for (const f of ["stake", "unstake", "pending", "acc", "accounted"]) expect(codecs.Vault.hasFunction(f), f).toBe(false);
    expect(codecs.Vault.encodeCall("deposit", [2n, PLAYER])).toEqual(["0x2", "0x0", PLAYER]);
    expect(codecs.Vault.encodeCall("withdraw", [2n, PLAYER, PLAYER])).toEqual(["0x2", "0x0", PLAYER, PLAYER]);
    expect(codecs.Vault.encodeCall("redeem", [2n, PLAYER, PLAYER])).toEqual(["0x2", "0x0", PLAYER, PLAYER]);
    expect(codecs.Vault.decodeResult("exit_fee", ["0x64"])).toBe(100);
    for (const f of ["approve", "balance_of", "total_supply"]) expect(codecs.PavedToken.hasFunction(f)).toBe(true);
  });
});

describe("amounts: BigInt base units, never floats", () => {
  test("P = 2k USDC for k in 1..10, the boost 1 + k/100", () => {
    expect(STAKES).toEqual([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);
    expect(STAKES.map((k) => priceOf(FAKE_UNIT, k))).toEqual(STAKES.map((k) => BigInt(k) * 2_000_000n));
    expect(formatUnits(priceOf(FAKE_UNIT, 10), 6)).toBe("20");
    expect(boostBps(1)).toBe(10_100n);
    expect(boostBps(10)).toBe(11_000n);
    expect(formatBps(boostBps(3))).toBe("1.03");
    expect(() => priceOf(FAKE_UNIT, 0)).toThrow(RangeError);
    expect(() => priceOf(FAKE_UNIT, 11)).toThrow(RangeError);
    expect(() => priceOf(FAKE_UNIT, 1.5)).toThrow(RangeError);
  });

  test("referral 5 % of the price", () => {
    expect(referralOf(20_000_000n)).toBe(1_000_000n);
  });

  test("parse and format without floats, 18 decimals included", () => {
    expect(parseUnits("1.000000000000000001", 18)).toBe(10n ** 18n + 1n);
    expect(parseUnits("0.1234567", 6)).toBeNull();
    expect(parseUnits("0", 6)).toBeNull();
    expect(parseUnits("1e3", 6)).toBeNull();
    expect(formatUnits(10n ** 18n + 1n, 18)).toBe("1.000000000000000001");
    expect(formatUnits(1_500_000n, 6, 2)).toBe("1.5");
  });

  test("min_out: the pool quote less 1 % by default, rounded down, the slippage capped at 5 %", () => {
    expect(DEFAULT_SLIPPAGE_BPS).toBe(100n);
    expect(MAX_SLIPPAGE_BPS).toBe(500n);
    expect(minOutFor(1_000n)).toBe(990n);
    expect(minOutFor(999n)).toBe(989n);
    expect(minOutFor(1_000n, 500n)).toBe(950n);
    expect(() => minOutFor(1_000n, 501n)).toThrow(RangeError);
  });

  test("P-34: a paid game expires 24 h after its purchase; day D settles after D+1 ends", () => {
    expect(expiresAt(1_000)).toBe(1_000 + 86_400);
    expect(settlesAfter(DAY)).toBe((DAY + 2) * 86_400);
  });
});

describe("deployment: the economy is configured from the E3 devnet.json", () => {
  test("today's devnet.json has the four economy addresses (USDC is Faucet on devnet)", () => {
    const file = devnetFile as DeploymentFile & { contracts: Record<string, { address: string }> };
    const fromFile = resolveDeployment({ network: "devnet", file });
    const economy = resolveEconomyDeployment({ base: fromFile, file });
    expect(economy.configured).toBe(true);
    expect(economy.missing).toEqual([]);
    expect(economy.addresses).toEqual({
      Economy: file.contracts.Economy.address,
      PavedToken: file.contracts.PavedToken.address,
      Vault: file.contracts.Vault.address,
      USDC: file.contracts.Faucet.address,
    });
    for (const address of Object.values(economy.addresses)) expect(BigInt(address)).not.toBe(0n);
    expect(createEconomyClient(economy, new PavedClient(fromFile, {} as PavedRpc))).not.toBeNull();
  });

  test("the file's E3 keys (Faucet on devnet) and the env, the env first", () => {
    const file = { contracts: { Economy: { address: "0x20" }, PavedToken: { address: "0x21" }, Vault: { address: "0x22" }, Faucet: { address: "0x23" } } };
    const fromFile = resolveDeployment({ network: "devnet", file });
    expect(resolveEconomyDeployment({ base: fromFile, file }).addresses).toEqual({ Economy: "0x20", PavedToken: "0x21", Vault: "0x22", USDC: "0x23" });
    // One resolution: the economy's USDC is the very value the faucet mints on.
    expect(resolveEconomyDeployment({ base: fromFile, file }).addresses.USDC).toBe(fromFile.faucet);
    expect(resolveEconomyDeployment({ base: fromFile, file, env: { vault: "0x99" } }).addresses.Vault).toBe("0x99");
    expect(resolveEconomyDeployment({ base: resolveDeployment({ network: "devnet" }), env: ECON }).configured).toBe(false);
  });

  test("the entry token is explicit: on devnet and Sepolia USDC is contracts.Faucet, a stray contracts.USDC is never read", () => {
    const contracts = { Economy: { address: "0x20" }, PavedToken: { address: "0x21" }, Vault: { address: "0x22" }, Faucet: { address: "0x23" }, USDC: { address: "0x77" } };
    for (const network of ["devnet", "sepolia"]) {
      const b = resolveDeployment({ network, file: { contracts: { Faucet: contracts.Faucet } }, env: { rpcUrl: "http://x", addresses: { Challenge: "0x2" } } });
      expect(resolveEconomyDeployment({ base: b, file: { contracts } }).addresses.USDC, network).toBe("0x23");
      // Without a Faucet there is no fallback to contracts.USDC: the economy is not configured.
      const { Faucet: _, ...noFaucet } = contracts;
      const bare = resolveDeployment({ network, env: { rpcUrl: "http://x", addresses: { Challenge: "0x2" } } });
      const none = resolveEconomyDeployment({ base: bare, file: { contracts: noFaucet } });
      expect(none.addresses.USDC, network).toBe("");
      expect(none.configured, network).toBe(false);
      expect(none.missing, network).toContain("USDC address");
    }
  });

  test("VITE_USDC_ADDRESS is ignored on devnet and Sepolia: the entry token is the Faucet only; on mainnet the env comes first", () => {
    const contracts = { Economy: { address: "0x20" }, PavedToken: { address: "0x21" }, Vault: { address: "0x22" }, Faucet: { address: "0x23" }, USDC: { address: "0x77" } };
    for (const network of ["devnet", "sepolia"]) {
      const b = resolveDeployment({ network, file: { contracts: { Faucet: contracts.Faucet } }, env: { rpcUrl: "http://x", addresses: { Challenge: "0x2" } } });
      expect(resolveEconomyDeployment({ base: b, file: { contracts }, env: { usdc: "0x99" } }).addresses.USDC, network).toBe("0x23");
      // Not even a missing Faucet lets the env in.
      const { Faucet: _, ...noFaucet } = contracts;
      const bare = resolveDeployment({ network, env: { rpcUrl: "http://x", addresses: { Challenge: "0x2" } } });
      expect(resolveEconomyDeployment({ base: bare, file: { contracts: noFaucet }, env: { usdc: "0x99" } }).addresses.USDC, network).toBe("");
    }
    const main = resolveDeployment({ network: "mainnet", file: { chain_id: "0x534e5f4d41494e", contracts }, env: { rpcUrl: "http://x", addresses: { Challenge: "0x2" } } });
    expect(resolveEconomyDeployment({ base: main, file: { contracts }, env: { usdc: "0x99" } }).addresses.USDC).toBe("0x99");
  });

  test("on mainnet contracts.USDC is used and no faucet resolves, even from a file that holds a Faucet", () => {
    const contracts = { Economy: { address: "0x20" }, PavedToken: { address: "0x21" }, Vault: { address: "0x22" }, Faucet: { address: "0x23" }, USDC: { address: "0x77" } };
    const b = resolveDeployment({ network: "mainnet", file: { chain_id: "0x534e5f4d41494e", contracts }, env: { rpcUrl: "http://x", addresses: { Challenge: "0x2" } } });
    expect(b.faucet).toBe("");
    expect(resolveEconomyDeployment({ base: b, file: { contracts } }).addresses.USDC).toBe("0x77");
    expect(resolveEconomyDeployment({ base: b, file: { contracts: { ...contracts, USDC: undefined } } }).addresses.USDC).toBe("");
  });
});

describe("purchase: approve USDC, then Challenge.spawn(stake, referrer, min_out), in one multicall", () => {
  test("approves exactly the price to Challenge; min_out is the pool quote of the burn quote's swap less 1 %, never the hint", async () => {
    const { economy, econWriter, sent } = setup();
    const result = await econWriter.purchase({ stake: 3, confirmedPrice: 6_000_000n, confirmedMinOut: 1n, referrer: null });
    expect(result.gameId).toBe(9);
    const [calls] = sent();
    expect(calls.map((c) => [c.contractAddress, c.entrypoint])).toEqual([[ECON.usdc, "approve"], [ADDR.Challenge, "spawn"]]);
    expect(calls[0].calldata).toEqual([ADDR.Challenge, "0x5b8d80", "0x0"]); // 6_000_000 as u256
    const quote = await economy.quote(3);
    // D-31: only the burn quote is swapped; the margin goes to the Vault in USDC.
    expect(quote.burnQuote + quote.margin).toBe(quote.price);
    const poolOut = (quote.burnQuote * 95n * 80n * 10n ** 18n) / (100n * 1_000_000n); // the fee included
    const minOut = (poolOut * 9_900n) / 10_000n;
    expect(typeof minOut).toBe("bigint");
    expect(minOut).toBe(await economy.expectedMinOut(3));
    // The hint (the burn quote alone, at the guard's rate) is never sent.
    expect(minOut).not.toBe(quote.minOutHint);
    expect(calls[1].calldata).toEqual(["0x3", "0x0", `0x${minOut.toString(16)}`, "0x0"]);
  });

  test("the referral changes no amount the player pays, nor the swap: min_out is the burn quote's with or without it (D-31)", async () => {
    const s = setup();
    const without = await s.econWriter.planPurchase({ stake: 10, confirmedPrice: 20_000_000n, confirmedMinOut: 1n, referrer: null });
    const withRef = await setup().econWriter.planPurchase({ stake: 10, confirmedPrice: 20_000_000n, confirmedMinOut: 1n, referrer: REFERRER });
    expect(withRef.price).toBe(without.price);
    expect(withRef.calls[0]).toEqual(without.calls[0]); // the same approve
    expect(without.swapIn).toBe(14_000_000n);
    expect(withRef.swapIn).toBe(without.swapIn);
    expect(withRef.swapIn).toBe(withRef.quote.burnQuote);
    expect(withRef.minOut).toBe(await s.economy.expectedMinOut(10, new FakePoolQuoter()));
    expect(withRef.minOut).toBe(without.minOut);
    expect(withRef.calls[1].calldata[1]).toBe(REFERRER);
    expect(without.calls[1].calldata[1]).toBe("0x0");
  });

  // D-25 (E): a referrer is any non-zero address other than the payer, the Challenge and the Economy, registered or not.
  test("the referrer rule: none or zero is sent as 0x0; any other address is sent; the payer, Challenge and Economy are refused, nothing sent", async () => {
    for (const none of [null, "", "0x0", "0x000"]) {
      expect((await setup().econWriter.planPurchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: none })).referrer).toBe("0x0");
    }
    // An address nobody registered (there is no registration any more) is a referrer.
    const unregistered = "0x0123456789abcdef";
    expect((await setup().econWriter.planPurchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: unregistered })).referrer).toBe(
      "0x123456789abcdef",
    );
    // The payer, the deployment's Challenge (0x2) and its Economy (0x10), in any spelling (padded, upper case): refused with the
    // same plain message, and nothing is executed. (The Vault, the router and Account are sent as 0x0: the next test.)
    const refused: Array<[string, string]> = [
      [PLAYER, "payer"], [`0x${"0".repeat(63)}5`, "payer"], ["0X5", "payer"],
      [ADDR.Challenge, "challenge"], [`0x${"0".repeat(63)}2`, "challenge"],
      [ECON.economy, "economy"], ["0X10", "economy"],
    ];
    for (const [address, who] of refused) {
      const { econWriter, execute } = setup();
      const error = await econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: address }).catch((e: unknown) => e);
      expect(error, address).toBeInstanceOf(RefusedReferrerError);
      expect(error).toBeInstanceOf(WriteError);
      expect((error as RefusedReferrerError).who).toBe(who);
      expect((error as Error).message).toBe("This address cannot be your referrer. Nothing was sent.");
      expect(execute).not.toHaveBeenCalled();
    }
    const contracts = { challenge: ADDR.Challenge, economy: ECON.economy };
    expect(referrerOf(REFERRER, PLAYER, contracts)).toBe(REFERRER);
    expect(() => referrerOf(PLAYER, PLAYER, contracts)).toThrow(RefusedReferrerError);
    expect(refusedReferrer(ECON.vault, PLAYER, contracts)).toBeNull();
    // A deployment without an Economy address refuses no address in its name (an empty address names nothing).
    expect(refusedReferrer(REFERRER, null, { challenge: "", economy: "" })).toBeNull();
  });

  // `Economy.pay` ignores the Vault, the router and the seller (Account) as referrers: the swap must be the no-referral one.
  test("a Vault, router or Account referrer is sent as 0x0, with the no-referral swap input and min_out", async () => {
    const none = await setup().econWriter.planPurchase({ stake: 4, confirmedPrice: 8_000_000n, confirmedMinOut: 1n, referrer: null });
    expect(none.swapIn).toBe(5_600_000n);
    for (const ignored of [ECON.vault, FAKE_ROUTER, ADDR.Account, `0x${"0".repeat(62)}12`, "0X3"]) {
      const { econWriter, sent } = setup();
      const plan = await econWriter.planPurchase({ stake: 4, confirmedPrice: 8_000_000n, confirmedMinOut: 1n, referrer: ignored });
      expect(plan.referrer, ignored).toBe("0x0");
      expect(plan.swapIn).toBe(none.swapIn);
      expect(plan.minOut).toBe(none.minOut);
      expect(plan.calls[1].calldata[1]).toBe("0x0");
      // The page's read of the referrer failed, so it kept the link's: the writer maps it all the same.
      await econWriter.purchase({ stake: 4, confirmedPrice: 8_000_000n, confirmedMinOut: none.minOut, referrer: ignored });
      expect(sent()[0][1].calldata).toEqual(["0x4", "0x0", `0x${none.minOut.toString(16)}`, "0x0"]);
    }
    // The router is the one read in the prepare, not a constant: a moved router is no longer ignored (and is refused by the pin).
    const { economy, econWriter } = setup();
    economy.router_ = "0xbad";
    await expect(econWriter.planPurchase({ stake: 4, confirmedPrice: 8_000_000n, confirmedMinOut: 1n, referrer: FAKE_ROUTER })).rejects.toBeInstanceOf(RouterNotPinnedError);
  });

  test("the game and the pack map a referrer with the same function (paidReferrer)", () => {
    expect(packReferrer).toBe(paidReferrer);
    expect(paidReferrer(REFERRER, PLAYER, economyDeployment, { router: FAKE_ROUTER, seller: "0x0" })).toBe(REFERRER);
    expect(paidReferrer(FAKE_ROUTER, PLAYER, economyDeployment, { router: FAKE_ROUTER, seller: "0x0" })).toBe("0x0");
    expect(paidReferrer(REFERRER, PLAYER, economyDeployment, { router: FAKE_ROUTER, seller: REFERRER })).toBe("0x0");
    expect(paidReferrer(REFERRER, PLAYER, economyDeployment, { router: FAKE_ROUTER, seller: "0x0" })).toBe(REFERRER);
  });

  // VALUE-FIX's note: `Account` (the seller, `Setup` before #1182) is optional in the base deployment, so the seller is read from the chain in the same prepare.
  test("an Account referrer when the deployment lacks Account: Economy.seller(), read in the prepare, is sent as 0x0", async () => {
    const noAccount = { Challenge: ADDR.Challenge, Token: ADDR.Token };
    const none = await setup({ addresses: noAccount }).econWriter.planPurchase({ stake: 4, confirmedPrice: 8_000_000n, confirmedMinOut: 1n, referrer: null });
    // Without the read, Account would be a paid referrer here: the seller unset reads 0x0, and the referrer is sent.
    const unset = setup({ addresses: noAccount });
    expect((await unset.econWriter.planPurchase({ stake: 4, confirmedPrice: 8_000_000n, confirmedMinOut: 1n, referrer: ADDR.Account })).referrer).toBe(ADDR.Account);
    const { economy, econWriter, sent } = setup({ addresses: noAccount });
    economy.seller_ = ADDR.Account;
    const plan = await econWriter.planPurchase({ stake: 4, confirmedPrice: 8_000_000n, confirmedMinOut: 1n, referrer: `0x${"0".repeat(63)}3` });
    expect([plan.seller, plan.referrer, plan.swapIn, plan.minOut]).toEqual([ADDR.Account, "0x0", none.swapIn, none.minOut]);
    economy.calls.length = 0;
    await econWriter.purchase({ stake: 4, confirmedPrice: 8_000_000n, confirmedMinOut: none.minOut, referrer: ADDR.Account });
    // Read at every send, beside the router.
    expect(economy.calls).toEqual(expect.arrayContaining(["router", "seller"]));
    expect(sent()[0][1].calldata).toEqual(["0x4", "0x0", `0x${none.minOut.toString(16)}`, "0x0"]);
  });

  test("a seller that cannot be read sends nothing", async () => {
    const { economy, econWriter, execute } = setup();
    const seller = economy.seller.bind(economy);
    economy.seller = async () => (await seller(), Promise.reject(new Error("rpc down")));
    await expect(econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null })).rejects.toThrow(/Cannot read the price/);
    expect(execute).not.toHaveBeenCalled();
  });

  test("P-65: a prompt the player declines is a refusal (WalletRejectedError), never an unknown outcome: no hash", async () => {
    for (const declined of [undefined, { code: "CANCELED", message: "Canceled" }, new Error("User rejected the request"), { code: 113, message: "An error occurred (USER_REFUSED_OP)" }]) {
      const { econWriter, execute } = setup({ execute: () => Promise.reject(declined) });
      const error = await econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null }).catch((e: unknown) => e);
      expect(error, String(declined)).toBeInstanceOf(WalletRejectedError);
      expect(error).not.toBeInstanceOf(PurchaseOutcomeUnknownError);
      expect((error as WriteError).transactionHash).toBeUndefined();
      expect((error as Error).message).toBe("You declined in your wallet: nothing was sent.");
      expect(execute).toHaveBeenCalledTimes(1);
    }
    // Not a decline: a bare null, a node's "Transaction rejected" message. A plain refusal (no hash, nothing sent) as before.
    for (const other of [null, new Error("Transaction rejected: insufficient max fee")]) {
      const { econWriter } = setup({ execute: () => Promise.reject(other) });
      const error = await econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null }).catch((e: unknown) => e);
      expect(error, String(other)).toBeInstanceOf(WriteError);
      expect(error).not.toBeInstanceOf(WalletRejectedError);
      expect((error as WriteError).transactionHash).toBeUndefined();
    }
    // A failure at fee estimation stays a plain refusal with the node's message.
    const { econWriter } = setup({ execute: () => Promise.reject(new Error("Fee estimation failed: insufficient balance")) });
    const error = await econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null }).catch((e: unknown) => e);
    expect(error).toBeInstanceOf(WriteError);
    expect(error).not.toBeInstanceOf(WalletRejectedError);
    expect(isWalletRejection(new Error("execution reverted: ERC20: insufficient allowance"))).toBe(false);
  });

  test("VALUE-POLISH: an execute failure that may come after sending is SendUnconfirmedError, a refusal before sending a plain WriteError", async () => {
    const request = { stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null };
    // A timeout, a lost connection, an answer that cannot be read: the node may have the transaction, its hash never returned.
    const lost = [
      new Error("fetch failed"),
      new Error("Request timed out"),
      { code: 63, message: "RPC: starknet_addInvokeTransaction: 63: An unexpected error occurred" },
      { code: 59, message: "A transaction with the same hash already exists in the mempool" },
      null,
      new Error("Tile: not compatible"),
    ];
    for (const failure of lost) {
      const { econWriter } = setup({ execute: () => Promise.reject(failure) });
      const error = await econWriter.purchase(request).catch((e: unknown) => e);
      expect(error, String((failure as { message?: string } | null)?.message ?? failure)).toBeInstanceOf(SendUnconfirmedError);
      expect((error as WriteError).transactionHash).toBeUndefined();
      expect(error).not.toBeInstanceOf(PurchaseOutcomeUnknownError);
    }
    // The node's refusal before accepting it (by code, or by the starknet.js message), a simulation's revert, a fee estimate.
    const refused = [
      { code: 41, message: "Transaction execution error" },
      { code: 55, message: "Account validation failed" },
      new Error("RPC: starknet_estimateFee with params {}\n\n 41: Transaction execution error: {}"),
      new Error("RPC: starknet_addInvokeTransaction with params {}\n\n 52: Invalid transaction nonce"),
      new Error("Fee estimation failed: insufficient balance"),
      new Error("execution reverted: ERC20: insufficient allowance"),
      new Error("Transaction rejected: insufficient max fee"),
    ];
    for (const failure of refused) {
      expect(refusedBeforeSending(failure), failure.message).toBe(true);
      const { econWriter } = setup({ execute: () => Promise.reject(failure) });
      const error = await econWriter.purchase(request).catch((e: unknown) => e);
      expect(error, failure.message).toBeInstanceOf(WriteError);
      expect(error, failure.message).not.toBeInstanceOf(SendUnconfirmedError);
    }
    // A known revert keeps its typed error.
    const { econWriter } = setup({ execute: () => Promise.reject(new Error("execution reverted: Challenge: spawn paused")) });
    expect(await econWriter.purchase(request).catch((e: unknown) => e)).toBeInstanceOf(SpawnPausedError);
  });

  test("a changed price sends nothing", async () => {
    const { economy, gameViews, econWriter, execute } = setup();
    gameViews.price = { token: ECON.usdc, amount: 3_000_000n };
    economy.unit = 3_000_000n;
    await expect(econWriter.purchase({ stake: 2, confirmedPrice: 4_000_000n, confirmedMinOut: 1n, referrer: null })).rejects.toBeInstanceOf(PurchasePriceChangedError);
    expect(execute).not.toHaveBeenCalled();
  });

  test("no pool quoter, a zero quote or a failed one: nothing sent (a min_out of 0 is refused)", async () => {
    const request = { stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null };
    expect(POOL_QUOTE_CONFIRMED).toBe(true);
    const none = setup({ pool: null });
    await expect(none.econWriter.purchase(request)).rejects.toThrow("No pool quote: nothing was sent");
    const zero = setup();
    zero.pool!.zero = true;
    await expect(zero.econWriter.purchase(request)).rejects.toBeInstanceOf(PoolCannotFillError);
    const failed = setup();
    failed.pool!.fail = "down";
    await expect(failed.econWriter.purchase(request)).rejects.toThrow(`${POOL_QUOTE_UNAVAILABLE} Nothing was sent.`);
    for (const s of [none, zero, failed]) expect(s.execute).not.toHaveBeenCalled();
    // A real client has the Economy's quoter (E2's `quote_swap`).
    expect(createEconomyClient(economyDeployment, new PavedClient(base, {} as PavedRpc), new FakeEconomy())!.poolQuoter).toBeInstanceOf(EconomyPoolQuoter);
  });

  test("slippage: shown in bps, at most 5 %", async () => {
    const s = setup();
    const at5 = await s.econWriter.planPurchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null, slippageBps: 500n });
    expect(at5.minOut).toBe((at5.poolOut * 9_500n) / 10_000n);
    await expect(s.econWriter.planPurchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null, slippageBps: 600n })).rejects.toThrow(/Slippage is 0 to 500 bps/);
  });

  test("a slippage that is not a bigint (NaN from a bad field) is a WriteError, never a raw TypeError, and sends nothing", async () => {
    const { econWriter, execute } = setup();
    // NaN and a number both pass the two comparisons with a bigint; only the type check refuses them.
    for (const bad of [Number.NaN, 100, "100"] as unknown[]) {
      const error = await econWriter.planPurchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null, slippageBps: bad as bigint }).catch((e) => e);
      expect(error).toBeInstanceOf(WriteError);
      expect(error.message).toMatch(/Slippage is 0 to 500 bps/);
    }
    expect(execute).not.toHaveBeenCalled();
  });

  test("a malformed referrer is a WriteError, never a raw SyntaxError, and sends nothing", async () => {
    const { econWriter, execute } = setup();
    for (const referrer of ["abc", "0xzz", `0x${"f".repeat(64)}`]) {
      const error = await econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer }).catch((e: unknown) => e);
      expect(error).toBeInstanceOf(WriteError);
      expect((error as Error).message).toMatch(/Not a referrer address/);
    }
    expect(execute).not.toHaveBeenCalled();
  });

  test("a receipt without GameSpawned is 'sent, outcome unknown' with its hash, not a failure", async () => {
    const { econWriter, execute } = setup({ receiptEvents: [] });
    const error = await econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null }).catch((e: unknown) => e);
    expect(error).toBeInstanceOf(PurchaseOutcomeUnknownError);
    expect((error as PurchaseOutcomeUnknownError).transactionHash).toBe("0x1");
    expect((error as Error).message).toBe("Purchase sent (0x1), outcome unknown: check your games before buying again");
    expect(execute).toHaveBeenCalledTimes(1);
  });

  test("sent, then the receipt wait throws (timeout, RPC drop): outcome unknown with the hash; a revert stays a failure", async () => {
    const dropped = setup({ wait: async () => Promise.reject(new Error("socket hang up")) });
    const error = await dropped.econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null }).catch((e: unknown) => e);
    expect(error).toBeInstanceOf(PurchaseOutcomeUnknownError);
    expect((error as PurchaseOutcomeUnknownError).transactionHash).toBe("0x1");

    const reverted = setup({ wait: async () => ({ execution_status: "REVERTED", revert_reason: "Economy: slippage" }) });
    const revert = await reverted.econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null }).catch((e: unknown) => e);
    expect(revert).toBeInstanceOf(WriteError);
    expect(revert).not.toBeInstanceOf(PurchaseOutcomeUnknownError);
    expect((revert as WriteError).reverted).toBe(true);
    expect((revert as Error).message).toBe("Economy: slippage");
  });

  test("a failed read sends nothing", async () => {
    const { economy, econWriter, execute } = setup();
    economy.fail = "node down";
    await expect(econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null })).rejects.toThrow(/Cannot read the price: node down/);
    expect(execute).not.toHaveBeenCalled();
  });

  test("another entry token, a quote that disagrees, a bad stake, a free entry: nothing sent", async () => {
    const a = setup();
    a.gameViews.price = { token: "0x4", amount: FAKE_UNIT };
    await expect(a.econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null })).rejects.toThrow(/not paid in USDC/);
    const b = setup();
    b.economy.unit = 1n;
    await expect(b.econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null })).rejects.toThrow(/quote disagrees/);
    const c = setup();
    await expect(c.econWriter.purchase({ stake: 11, confirmedPrice: 22_000_000n, confirmedMinOut: 1n, referrer: null })).rejects.toThrow(WriteError);
    const d = setup();
    d.gameViews.price = { token: ECON.usdc, amount: 0n };
    await expect(d.econWriter.purchase({ stake: 1, confirmedPrice: 0n, confirmedMinOut: 1n, referrer: null })).rejects.toThrow(/no price/);
    for (const s of [a, b, c, d]) expect(s.execute).not.toHaveBeenCalled();
  });

  test("serialised with the game's writes: a second write while one is pending is refused", async () => {
    let release!: () => void;
    const { econWriter, writer, execute } = setup({ execute: () => new Promise((r) => (release = () => r({ transaction_hash: "0x1" }))) });
    const first = econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null });
    await vi.waitFor(() => expect(execute).toHaveBeenCalledTimes(1));
    await expect(writer.discard({ mode: "challenge", gameId: 1 })).rejects.toThrow(/Another write is pending/);
    await expect(econWriter.withdrawAll({ confirmedShares: 1n })).rejects.toThrow(/Another write is pending/);
    release();
    await first;
    expect(execute).toHaveBeenCalledTimes(1);
  });
});

describe("settle: the player's claim of PAVED, after the day", () => {
  const settled = {
    from_address: ECON.economy,
    keys: [hash.getSelectorFromName("Settled"), "0x7", "0x9"],
    data: [`0x${DAY.toString(16)}`, "0xfa0", "0xd19", "0xde0b6b3a7640000"], // day u64, score u32, threshold u64, reward u128
  };

  test("sends settle([ids]) and decodes Settled from the Economy", async () => {
    const { economy, econWriter, sent } = setup({ receiptEvents: [settled] });
    economy.terms_.set(7, fakeTerms({ stake: 2, day: DAY, score: 4000 }));
    const result = await econWriter.settle([7]);
    expect(sent()[0]).toEqual([{ contractAddress: ECON.economy, entrypoint: "settle", calldata: ["0x1", "0x7"] }]);
    expect(result.events[0].name).toBe("Settled");
    expect(result.events[0].fields.reward).toBe(10n ** 18n);
  });

  test("a recorded expired game is settled, not refused: the contract settles it for 0 (P-34), and noReward says so", async () => {
    const zero = { ...settled, data: [`0x${DAY.toString(16)}`, "0x0", "0xd19", "0x0"] }; // score 0, reward 0
    const { economy, econWriter, sent } = setup({ receiptEvents: [zero] });
    economy.terms_.set(7, fakeTerms({ stake: 2, day: DAY, score: 0, expired: true }));
    economy.terms_.set(8, fakeTerms({ stake: 1, day: DAY, score: 4000 }));
    const result = await econWriter.settle([7, 8]);
    expect(sent()[0]).toEqual([{ contractAddress: ECON.economy, entrypoint: "settle", calldata: ["0x2", "0x7", "0x8"] }]);
    expect(result.noReward).toEqual([7]);
    expect(result.events[0].fields.reward).toBe(0n);
    // Alone, the same: one call, its reward said to be 0 before the receipt.
    const one = setup({ receiptEvents: [zero] });
    one.economy.terms_.set(7, fakeTerms({ stake: 2, day: DAY, expired: true }));
    expect((await one.econWriter.settle([7])).noReward).toEqual([7]);
    expect(one.sent()).toHaveLength(1);
    // A game that is not expired is not listed.
    const live = setup({ receiptEvents: [] });
    live.economy.terms_.set(8, fakeTerms({ stake: 1, day: DAY }));
    expect((await live.econWriter.settle([8])).noReward).toEqual([]);
  });

  test("several ids: [n, id...], duplicates sent once", async () => {
    const { economy, econWriter, sent } = setup({ receiptEvents: [] });
    for (const id of [7, 8, 300]) economy.terms_.set(id, fakeTerms({ stake: 1, day: DAY }));
    await econWriter.settle([7, 300, 7, 8, 300]);
    expect(sent()[0][0].calldata).toEqual(["0x3", "0x7", "0x12c", "0x8"]);
  });

  test("'now' is the latest block's timestamp when the provider has one, not the device clock", async () => {
    const economy = new FakeEconomy();
    economy.terms_.set(7, fakeTerms({ stake: 1, day: DAY }));
    const gameViews = new FakeGameViews();
    const execute = vi.fn(async () => ({ transaction_hash: "0x1" }));
    const block = { timestamp: settlesAfter(DAY) - 1 };
    const rpc = {
      callContract: async () => [],
      getChainId: async () => FAKE_CHAIN_ID,
    getChainId: async () => FAKE_CHAIN_ID,
      getEvents: async () => ({ events: [] }),
      waitForTransaction: async () => ({ execution_status: "SUCCEEDED", events: [] }),
      getBlock: async () => block,
    } as unknown as PavedRpc;
    const client = new PavedClient(base, rpc, createCodecs(), gameViews);
    const writer = createEconomyClient(economyDeployment, client, economy, new FakePoolQuoter())!.writer(client.writer({ address: PLAYER, execute }));
    // The device clock (2026) is long past day 20,000; the chain's block is not.
    await expect(writer.settle([7])).rejects.toThrow(/Game 7 settles after/);
    block.timestamp += 1;
    await writer.settle([7]);
    expect(execute).toHaveBeenCalledTimes(1);
  });

  test("refused, sending nothing, as Economy.settle refuses: day running, not recorded (not over, or expired unplayed), not bought; and already settled (skipped on chain); a failed read", async () => {
    const cases: Array<[string, (s: ReturnType<typeof setup>) => void, RegExp, number?]> = [
      ["day D before D+1 ends", () => {}, /settles after/, settlesAfter(DAY) - 1],
      ["not over", (s) => s.economy.terms_.set(7, fakeTerms({ stake: 2, day: DAY, recorded: false })), /not over yet/, DAY * 86_400 + 3_600],
      ["expired and recorded, its day not closable yet ('Economy: day cannot close yet')", (s) => s.economy.terms_.set(7, fakeTerms({ stake: 2, day: DAY, expired: true })), /settles after/, settlesAfter(DAY) - 1],
      // Never recorded: the contract refuses it ('Economy: not recorded'), expired or not.
      ["never recorded, past its 24 h", (s) => s.economy.terms_.set(7, fakeTerms({ stake: 2, day: DAY, recorded: false })), /expired: no reward/, expiresAt(DAY * 86_400)],
      ["never recorded, past its day", (s) => s.economy.terms_.set(7, fakeTerms({ stake: 2, day: DAY, recorded: false })), /expired: no reward/],
      ["settled", (s) => s.economy.terms_.set(7, fakeTerms({ stake: 2, day: DAY, settled: true })), /already settled/],
      ["not bought", (s) => s.economy.terms_.delete(7), /not bought/],
      ["read fails", (s) => (s.economy.fail = "down"), /Cannot read the game/],
    ];
    for (const [, arrange, error, now] of cases) {
      const s = setup({ now });
      s.economy.terms_.set(7, fakeTerms({ stake: 2, day: DAY }));
      arrange(s);
      await expect(s.econWriter.settle([7])).rejects.toThrow(error);
      expect(s.execute).not.toHaveBeenCalled();
    }
  });
});

describe("Vault (vPAVED, P-56): deposit, withdraw, withdraw all; no claim", () => {
  const P = 10n ** 18n;

  test("deposit approves exactly the amount, then deposit(amount, self)", async () => {
    const { economy, econWriter, sent } = setup({ receiptEvents: [] });
    economy.setBalance("paved", PLAYER, 5n * P);
    await econWriter.deposit(2n * P, { confirmedAmount: 2n * P });
    expect(sent()[0].map((c) => [c.contractAddress, c.entrypoint, c.calldata])).toEqual([
      [ECON.pavedToken, "approve", [ECON.vault, "0x1bc16d674ec80000", "0x0"]],
      [ECON.vault, "deposit", ["0x1bc16d674ec80000", "0x0", PLAYER]],
    ]);
  });

  test("a deposit whose prompt the player declines is a WalletRejectedError: nothing sent, no hash", async () => {
    const { economy, econWriter, execute } = setup({ receiptEvents: [], execute: () => Promise.reject(undefined) });
    economy.setBalance("paved", PLAYER, 5n * P);
    const error = await econWriter.deposit(2n * P, { confirmedAmount: 2n * P }).catch((e: unknown) => e);
    expect(error).toBeInstanceOf(WalletRejectedError);
    expect((error as WriteError).transactionHash).toBeUndefined();
    expect(execute).toHaveBeenCalledTimes(1);
  });

  test("withdraw(amount, self, self) up to max_withdraw; withdraw all redeems every vPAVED held", async () => {
    const s = setup({ receiptEvents: [] });
    s.economy.setShares(PLAYER, 2n * P);
    const { maxWithdraw } = await s.economy.vault(PLAYER);
    // The 5 % exit fee (the deployment's default) at a rate of 1: 2 PAVED of value pays 2 / 1.05, the fee rounded up.
    expect(maxWithdraw).toBe(2n * P - (2n * P * 500n + 10_499n) / 10_500n);
    await s.econWriter.withdraw(maxWithdraw, { confirmedAmount: maxWithdraw });
    await s.econWriter.withdrawAll({ confirmedShares: 2n * P });
    const hex = (v: bigint) => `0x${v.toString(16)}`;
    expect(s.sent().map((calls) => calls.map((c) => [c.contractAddress, c.entrypoint, c.calldata]))).toEqual([
      [[ECON.vault, "withdraw", [hex(maxWithdraw), "0x0", PLAYER, PLAYER]]],
      [[ECON.vault, "redeem", [hex(2n * P), "0x0", PLAYER, PLAYER]]],
    ]);
  });

  test("above max_withdraw is refused with a plain message, nothing sent", async () => {
    const s = setup({ receiptEvents: [] });
    s.economy.setShares(PLAYER, P);
    const { maxWithdraw } = await s.economy.vault(PLAYER);
    const error = await s.econWriter.withdraw(maxWithdraw + 1n, { confirmedAmount: maxWithdraw + 1n }).catch((e: unknown) => e);
    expect(error).toBeInstanceOf(VaultOverMaxWithdrawError);
    expect((error as VaultOverMaxWithdrawError).max).toBe(maxWithdraw);
    expect((error as Error).message).toBe(`More than you can withdraw: at most ${formatUnits(maxWithdraw, 18, 4)} PAVED now, the exit fee taken. Nothing was sent.`);
    // The value before the fee is above max_withdraw: the fee is counted.
    expect((await s.economy.vault(PLAYER)).value > maxWithdraw).toBe(true);
    expect(s.execute).not.toHaveBeenCalled();
  });

  test("a deposit that would mint no vPAVED is refused before sending", async () => {
    const s = setup({ receiptEvents: [] });
    s.economy.setBalance("paved", PLAYER, P);
    // A rate of about 2 PAVED per vPAVED (the margin raised it): 1 base unit mints 0 shares.
    s.economy.vaultAssets *= 2n;
    expect(await s.economy.previewDeposit(1n)).toBe(0n);
    const error = await s.econWriter.deposit(1n, { confirmedAmount: 1n }).catch((e: unknown) => e);
    expect(error).toBeInstanceOf(VaultZeroSharesError);
    expect((error as Error).message).toMatch(/too small to get any vPAVED/);
    expect(s.execute).not.toHaveBeenCalled();
  });

  test("a changed amount, too little, nothing to withdraw, or a failed read sends nothing", async () => {
    const s = setup({ receiptEvents: [] });
    s.economy.setBalance("paved", PLAYER, P);
    await expect(s.econWriter.deposit(2n * P, { confirmedAmount: P })).rejects.toBeInstanceOf(VaultAmountChangedError);
    await expect(s.econWriter.deposit(2n * P, { confirmedAmount: 2n * P })).rejects.toThrow(/Not enough PAVED/);
    await expect(s.econWriter.deposit(0n, { confirmedAmount: 0n })).rejects.toThrow(/above 0/);
    await expect(s.econWriter.withdrawAll({ confirmedShares: 0n })).rejects.toThrow(/No vPAVED to withdraw/);
    s.economy.setShares(PLAYER, P);
    await expect(s.econWriter.withdrawAll({ confirmedShares: 2n * P })).rejects.toBeInstanceOf(VaultAmountChangedError);
    s.economy.fail = "down";
    await expect(s.econWriter.withdraw(1n, { confirmedAmount: 1n })).rejects.toThrow(/Cannot read the Vault position/);
    await expect(s.econWriter.deposit(1n, { confirmedAmount: 1n })).rejects.toThrow(/Cannot read the/);
    expect(s.execute).not.toHaveBeenCalled();
  });

  test("the Vault's reverts read plainly: zero shares, over max withdraw or redeem, a missing allowance", async () => {
    const cases: Array<[string, new (...args: never[]) => Error, RegExp]> = [
      ["Vault: zero shares", VaultZeroSharesError, /too small to get any vPAVED/],
      ["ERC4626: exceeds max withdraw", VaultOverMaxWithdrawError, /More than you can withdraw now/],
      ["ERC4626: exceeds max redeem", VaultOverMaxWithdrawError, /More than you can withdraw now/],
      ["ERC20: insufficient allowance", VaultAllowanceError, /not allowed to take your PAVED/],
    ];
    for (const [reason, type, text] of cases) {
      const s = setup({ wait: async () => ({ execution_status: "REVERTED", revert_reason: `Failure reason: '${reason}'` }) });
      s.economy.setBalance("paved", PLAYER, P);
      s.economy.setShares(PLAYER, P);
      const error = await (reason.startsWith("ERC4626") ? s.econWriter.withdraw(1n, { confirmedAmount: 1n }) : s.econWriter.deposit(P, { confirmedAmount: P })).catch((e: unknown) => e);
      expect(error, reason).toBeInstanceOf(type);
      expect((error as Error).message, reason).toMatch(text);
      expect((error as WriteError).transactionHash, reason).toBe("0x1");
    }
  });
});

describe("Economy.split_bps() (P-56): the owner-set split, read from the chain", () => {
  const viewsOf = (felts: string[]) =>
    new RpcEconomyViews({ callContract: async (c: { entrypoint: string }) => (c.entrypoint === "split_bps" ? felts : []) }, economyDeployment, createEconomyCodecs());

  test("is in the committed ABI as a (u16, u16, u16) and decodes as burn, vault, referral", async () => {
    const fn = (economyAbi as Abi).flatMap((e) => (e.type === "interface" ? ((e as unknown as { items: Array<{ name: string; outputs: Array<{ type: string }> }> }).items) : [])).find((f) => f.name === "split_bps");
    expect(fn?.outputs).toEqual([{ type: "(core::integer::u16, core::integer::u16, core::integer::u16)" }]);
    expect(await viewsOf(["0x1cc8", "0xa48", "0x1f4"]).split()).toEqual({ burn: 7_368, vault: 2_632, referral: 500 });
  });

  test("a reply that is not a split of the price is a ViewError, never a misread figure", async () => {
    for (const felts of [["0x1cc8", "0xa48"], ["0x1cc8", "0xa48", "0x1f4", "0x0"], ["0x1cc8", "0xa49", "0x1f4"], ["0x10000", "0x0", "0x0"], ["0x1cc8", "0xa48", "0xa49"]]) {
      await expect(viewsOf(felts).split(), felts.join(",")).rejects.toBeInstanceOf(ViewError);
    }
  });

  test("the fake's quote follows its split: burn and referral of the price", async () => {
    const economy = new FakeEconomy();
    economy.split_ = { burn: 7_368, vault: 2_632, referral: 700 };
    const quote = await economy.quote(1);
    expect(quote.burnQuote).toBe((2_000_000n * 7_368n) / 10_000n);
    expect(quote.referral).toBe((2_000_000n * 700n) / 10_000n);
    expect(await economy.split()).toEqual(economy.split_);
  });
});

describe("RpcEconomyViews decode the stub layouts", () => {
  test("quote and vault, bigints for amounts", async () => {
    const felts: Record<string, string[]> = {
      quote: ["0x1e8480", "0x0", "0x155cc0", "0x0", "0x186a0", "0x0", "0x927c0", "0x0", "0x5", "0x0", "0x2710", "0x332858", "0xd19", "0x46d2", "0x5"],
      balance_of: ["0x2", "0x0"],
      convert_to_assets: ["0x3", "0x0"],
      max_withdraw: ["0x1", "0x0"],
      exit_fee: ["0x64"],
      total_assets: ["0x5", "0x0"],
      total_supply: ["0x4", "0x0"],
      preview_deposit: ["0x6", "0x0"],
      preview_withdraw: ["0x7", "0x0"],
      preview_redeem: ["0x8", "0x0"],
    };
    const provider = { callContract: async (c: { entrypoint: string }) => felts[c.entrypoint] };
    const views = new RpcEconomyViews(provider, economyDeployment, createEconomyCodecs());
    const quote = await views.quote(1);
    expect(quote.price).toBe(2_000_000n);
    expect(quote.minOutHint).toBe(5n);
    expect(quote.threshold).toBe(3353);
    expect(await views.vault(PLAYER)).toEqual({ shares: 2n, value: 3n, maxWithdraw: 1n, exitFeeBps: 100, totalAssets: 5n, totalSupply: 4n });
    expect([await views.previewDeposit(1n), await views.previewWithdraw(1n), await views.previewRedeem(1n)]).toEqual([6n, 7n, 8n]);
  });

  test("terms: E2's layout (time and expired included), sigma_bps read as a signed i16", async () => {
    const P = (1n << 251n) + 17n * (1n << 192n) + 1n;
    const time = DAY * 86_400 + 5;
    const felts = ["0x9", `0x${time.toString(16)}`, "0x4e20", "0x2", "0xde0b6b3a7640000", `0x${(P - 500n).toString(16)}`, "0x46d2", "0x5", "0xfa0", "0x1", "0x1", "0x0", "0x0"];
    const views = new RpcEconomyViews({ callContract: async () => felts }, economyDeployment, createEconomyCodecs());
    expect(await views.terms(7)).toEqual({
      player: "0x9", time, day: 20_000, stake: 2, reference: 10n ** 18n, sigmaBps: -500, slopeBps: 18_130, cap: 5, score: 4000, recorded: true, expired: true, settled: false, reward: 0n,
    });
    // A positive sigma, and the i16 bounds.
    for (const [felt, sigma] of [["0x1f4", 500], [`0x${(P - 32_768n).toString(16)}`, -32_768], ["0x7fff", 32_767]] as const) {
      const f = [...felts];
      f[5] = felt;
      const v = new RpcEconomyViews({ callContract: async () => f }, economyDeployment, createEconomyCodecs());
      expect((await v.terms(7)).sigmaBps).toBe(sigma);
    }
    // 32768 is no i16: the read fails, it does not wrap.
    const out = [...felts];
    out[5] = "0x8000";
    await expect(new RpcEconomyViews({ callContract: async () => out }, economyDeployment, createEconomyCodecs()).terms(7)).rejects.toBeInstanceOf(ViewError);
  });

  test("day: E2's widths (weight is a u32)", async () => {
    const views = new RpcEconomyViews({ callContract: async () => ["0x1", "0x2", "0x3", "0x4", "0x1"] }, economyDeployment, createEconomyCodecs());
    expect(await views.day(20_000)).toEqual({ prior: 1, sum: 2n, weight: 3, mean: 4, closed: true });
  });

  test("not configured: a ViewError, no call", async () => {
    const callContract = vi.fn();
    const views = new RpcEconomyViews({ callContract }, resolveEconomyDeployment({ base }), createEconomyCodecs());
    await expect(views.quote(1)).rejects.toBeInstanceOf(ViewError);
    expect(callContract).not.toHaveBeenCalled();
  });
});

describe("quote_swap (P-35): the real ABI's u256 in and out", () => {
  const pool = (felts: string[] | Error) => {
    const callContract = vi.fn(async (_call: { contractAddress: string; entrypoint: string; calldata: string[] }) => {
      if (felts instanceof Error) throw felts;
      return felts;
    });
    return { callContract, quoter: new EconomyPoolQuoter({ callContract }, economyDeployment, createEconomyCodecs().Economy) };
  };

  test("encodes usdc_in as (low, high) and decodes paved_out from (low, high), both past 2^128", async () => {
    const usdcIn = (3n << 128n) + 5n;
    const out = (7n << 128n) + 9n;
    const { callContract, quoter } = pool(["0x9", "0x7"]);
    expect(await quoter.quoteSwap(usdcIn)).toBe(out);
    expect(callContract).toHaveBeenCalledWith({ contractAddress: ECON.economy, entrypoint: "quote_swap", calldata: ["0x5", "0x3"] });
    expect(await pool(["0x1", "0x0"]).quoter.quoteSwap(2n)).toBe(1n);
  });

  test("a result of the wrong width is a ViewError (the ABI moved), not a misread figure", async () => {
    await expect(pool(["0x9"]).quoter.quoteSwap(1n)).rejects.toBeInstanceOf(ViewError);
    await expect(pool(["0x9", "0x7", "0x1"]).quoter.quoteSwap(1n)).rejects.toBeInstanceOf(ViewError);
  });

  test("through the real quoter: min_out is the quote less 1 %; a zero or failed quote refuses the purchase", async () => {
    const quoted = (felts: string[] | Error) => {
      const { quoter } = pool(felts);
      const s = setup({ pool: quoter as unknown as FakePoolQuoter });
      s.economy.guardRate_ = 0n; // arbitrary quotes: no guard rate to warn against
      return s;
    };
    const ok = quoted(["0x2710", "0x0"]); // 10,000
    expect((await ok.econWriter.planPurchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null })).minOut).toBe(9_900n);
    const zero = quoted(["0x0", "0x0"]);
    await expect(zero.econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null })).rejects.toBeInstanceOf(PoolCannotFillError);
    const down = quoted(new Error("node down"));
    await expect(down.econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null })).rejects.toThrow(POOL_QUOTE_UNAVAILABLE);
    await expect(down.econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null })).rejects.toMatchObject({ detail: "node down" });
    for (const s of [zero, down]) expect(s.execute).not.toHaveBeenCalled();
  });

  test("not deployed: a ViewError, no call", async () => {
    const callContract = vi.fn();
    const quoter = new EconomyPoolQuoter({ callContract }, resolveEconomyDeployment({ base }), createEconomyCodecs().Economy);
    await expect(quoter.quoteSwap(1n)).rejects.toBeInstanceOf(ViewError);
    expect(callContract).not.toHaveBeenCalled();
  });
});

describe("Settled: E2's widths (day u64, score u32, threshold u64, reward u128, one felt each)", () => {
  test("a threshold past 2^32 and a reward past 2^64 decode with no felt left over", () => {
    const codec = createEconomyCodecs().Economy;
    const threshold = (1n << 40n) + 1n;
    const reward = (1n << 100n) + 3n;
    const event = codec.decodeEvent({
      from_address: ECON.economy,
      keys: [hash.getSelectorFromName("Settled"), "0x7", "0x9"],
      data: ["0x4e20", "0xfa0", `0x${threshold.toString(16)}`, `0x${reward.toString(16)}`],
    });
    expect(event?.fields).toEqual({ gameId: 7, playerId: "0x9", day: 20_000, score: 4000, threshold: Number(threshold), reward });
    // The ABI's data members are exactly four felts: a fifth one would be a stub's u256 reward again.
    const members = (economyAbi as Abi).find((e) => e.type === "event" && e.name.endsWith("::Settled"))?.members ?? [];
    expect(members.filter((m) => m.kind === "data").map((m) => m.type)).toEqual([
      "core::integer::u64", "core::integer::u32", "core::integer::u64", "core::integer::u128",
    ]);
  });
});

describe("errors of the Economy as clear states", () => {
  const reverted = (reason: string) => setup({ wait: async () => ({ execution_status: "REVERTED", revert_reason: reason }) });

  test("purchase: 'swap below min_out' is 'the price moved, your USDC was not spent', with the hash", async () => {
    for (const reason of ["Economy: swap below min_out", `Failure reason: ${shortString.encodeShortString("Economy: swap below min_out")} ('Economy: swap below min_out')`, shortString.encodeShortString("Economy: swap below min_out")]) {
      const error = await reverted(reason).econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null }).catch((e: unknown) => e);
      expect(error).toBeInstanceOf(SwapBelowMinOutError);
      expect(error).toBeInstanceOf(WriteError);
      expect((error as SwapBelowMinOutError).reverted).toBe(true);
      expect((error as SwapBelowMinOutError).transactionHash).toBe("0x1");
      expect((error as Error).message).toBe("The price moved before your purchase went through: your USDC was not spent. Try again.");
    }
  });

  test("a revert moves no funds: the approve and the spawn are one transaction, so the failed one has no other call", async () => {
    const s = reverted("Economy: swap below min_out");
    await s.econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null }).catch(() => undefined);
    expect(s.sent()).toHaveLength(1); // one multicall, which the revert undoes whole
    expect(s.sent()[0].map((c) => c.entrypoint)).toEqual(["approve", "spawn"]);
  });

  test("settle: 'day cannot close yet' is 'cannot be settled yet'", async () => {
    const s = setup({ wait: async () => ({ execution_status: "REVERTED", revert_reason: "Economy: day cannot close yet" }) });
    s.economy.terms_.set(7, fakeTerms({ stake: 1, day: DAY }));
    const error = await s.econWriter.settle([7]).catch((e: unknown) => e);
    expect(error).toBeInstanceOf(SettleTooEarlyError);
    expect((error as Error).message).toBe("This day cannot be settled yet: try again after the next day ends.");
  });

  test("settle: each refusal is typed (P7a), before a send and from a revert after a race", async () => {
    // Before a send, from the terms read.
    const typed: Array<[string, (s: ReturnType<typeof setup>) => void, unknown, number?]> = [
      ["not bought", (s) => s.economy.terms_.delete(7), SettleUnknownGameError],
      ["not over", (s) => s.economy.terms_.set(7, fakeTerms({ stake: 2, day: DAY, recorded: false })), SettleNotRecordedError, DAY * 86_400 + 3_600],
      ["never recorded, past its 24 h", (s) => s.economy.terms_.set(7, fakeTerms({ stake: 2, day: DAY, recorded: false })), SettleNotRecordedError],
      ["day running", () => {}, SettleTooEarlyError, settlesAfter(DAY) - 1],
    ];
    for (const [, arrange, kind, now] of typed) {
      const s = setup({ now });
      s.economy.terms_.set(7, fakeTerms({ stake: 2, day: DAY }));
      arrange(s);
      const error = await s.econWriter.settle([7]).catch((e: unknown) => e);
      expect(error).toBeInstanceOf(kind);
      expect(error).toBeInstanceOf(WriteError);
      expect(s.execute).not.toHaveBeenCalled();
    }
    expect(await setup({}).econWriter.settle([9]).catch((e: unknown) => e)).toBeInstanceOf(SettleUnknownGameError);
    // From the revert of the one game asked for, with the hash.
    for (const [reason, kind, text] of [
      ["Economy: unknown game", SettleUnknownGameError, "Game 7 was not bought: nothing to settle"],
      ["Economy: not recorded", SettleNotRecordedError, "Game 7 is not over yet"],
    ] as const) {
      const s = setup({ wait: async () => ({ execution_status: "REVERTED", revert_reason: reason }) });
      s.economy.terms_.set(7, fakeTerms({ stake: 1, day: DAY }));
      const error = await s.econWriter.settle([7]).catch((e: unknown) => e);
      expect(error).toBeInstanceOf(kind);
      expect(error).toMatchObject({ message: text, reverted: true, transactionHash: "0x1" });
    }
  });

  test("the node refusing at fee estimation, before anything is sent, maps the same way (no hash, not reverted)", async () => {
    const refuse = (reason: string) => setup({ execute: async () => { throw new Error(`Account validation failed: ${reason}`); } });
    const bought = await refuse("Economy: swap below min_out").econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null }).catch((e: unknown) => e);
    expect(bought).toBeInstanceOf(SwapBelowMinOutError);
    expect(bought).toMatchObject({ transactionHash: undefined, reverted: false });
    const s = refuse("Economy: day cannot close yet");
    s.economy.terms_.set(7, fakeTerms({ stake: 1, day: DAY }));
    const settled = await s.econWriter.settle([7]).catch((e: unknown) => e);
    expect(settled).toBeInstanceOf(SettleTooEarlyError);
    expect(settled).toMatchObject({ transactionHash: undefined, reverted: false });
  });

  test("any other revert keeps its own message", async () => {
    const error = await reverted("Economy: wrong price").econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null }).catch((e: unknown) => e);
    expect(error).not.toBeInstanceOf(SwapBelowMinOutError);
    expect((error as Error).message).toBe("Economy: wrong price");
  });
});

describe("referrer bound: 2^251 - 256", () => {
  test("below it is sent; at or above it is a WriteError and nothing is sent", async () => {
    const bound = (1n << 251n) - 256n;
    const ok = await setup().econWriter.planPurchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: `0x${(bound - 1n).toString(16)}` });
    expect(ok.referrer).toBe(`0x${(bound - 1n).toString(16)}`);
    for (const value of [bound, bound + 1n, 1n << 251n]) {
      const s = setup();
      await expect(s.econWriter.purchase({ stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: `0x${value.toString(16)}` })).rejects.toThrow(/Not a referrer address/);
      expect(s.execute).not.toHaveBeenCalled();
    }
  });
});

describe("G4: new games paused (Challenge.spawn_paused)", () => {
  const request = { stake: 1, confirmedPrice: 2_000_000n, confirmedMinOut: 1n, referrer: null };
  const PAUSED_TEXT = "New Challenge games are paused for now. Games already started can still be played.";

  test("paused: a typed error with a plain message, nothing read for the quote, nothing sent", async () => {
    const s = setup();
    s.gameViews.paused = true;
    const error = await s.econWriter.purchase(request).catch((e: unknown) => e);
    expect(error).toBeInstanceOf(SpawnPausedError);
    expect(error).toBeInstanceOf(WriteError);
    expect((error as Error).message).toBe(PAUSED_TEXT);
    expect(s.execute).not.toHaveBeenCalled();
    expect(s.gameViews.calls).not.toContain("entry_price");
    expect(s.pool?.calls).toEqual([]);
  });

  test("planPurchase refuses the same way and builds no call", async () => {
    const s = setup();
    s.gameViews.paused = true;
    await expect(s.econWriter.planPurchase(request)).rejects.toBeInstanceOf(SpawnPausedError);
  });

  test("not paused: unchanged, the approve and the spawn are sent", async () => {
    const s = setup();
    const bought = await s.econWriter.purchase(request);
    expect(bought.gameId).toBe(9);
    expect(s.gameViews.calls).toContain("spawn_paused");
    expect(s.sent()[0].map((c) => c.entrypoint)).toEqual(["approve", "spawn"]);
  });

  test("the read fails: today's behaviour, the purchase goes on (the contract is the guard)", async () => {
    const s = setup();
    s.gameViews.paused = new Error("rpc down");
    await s.econWriter.purchase(request);
    expect(s.sent()).toHaveLength(1);
  });

  test("a revert 'Challenge: spawn paused' after a race maps to the same error, with the hash", async () => {
    for (const reason of ["Challenge: spawn paused", `Failure reason: ${shortString.encodeShortString("Challenge: spawn paused")} ('Challenge: spawn paused')`, shortString.encodeShortString("Challenge: spawn paused")]) {
      const s = setup({ wait: async () => ({ execution_status: "REVERTED", revert_reason: reason }) });
      const error = await s.econWriter.purchase(request).catch((e: unknown) => e);
      expect(error).toBeInstanceOf(SpawnPausedError);
      expect((error as Error).message).toBe(PAUSED_TEXT);
      expect(error).toMatchObject({ transactionHash: "0x1", reverted: true });
    }
  });

  test("the node refusing at fee estimation with that reason maps the same way (nothing sent)", async () => {
    const s = setup({ execute: async () => { throw new Error("Account validation failed: Challenge: spawn paused"); } });
    const error = await s.econWriter.purchase(request).catch((e: unknown) => e);
    expect(error).toBeInstanceOf(SpawnPausedError);
    expect(error).toMatchObject({ transactionHash: undefined, reverted: false });
  });

  test("settle is not blocked by the pause", async () => {
    const s = setup();
    s.gameViews.paused = true;
    s.economy.terms_.set(7, fakeTerms({ stake: 1, day: DAY }));
    await s.econWriter.settle([7]);
    expect(s.sent()[0].map((c) => c.entrypoint)).toEqual(["settle"]);
  });
});
