#!/usr/bin/env bun
// The player's loop on a fresh devnet (#1200, D1): the loop `paved::tests::assembly` plays, played here on a set
// `scripts/deploy.sh devnet` deployed, through real transactions only (no storage written, no cheat): the clock is the
// node's (`devnet_setTime`), and every transaction's calls between the game's contracts are counted in its trace
// (`starknet_traceTransaction`) against the same budgets as the assembly test. The moves: an attack's and a Trial
// game's are the first the node takes (a fee estimate fails on a refused move); the Expedition's and the Masterpiece's
// are chosen on a copy of the board kept by game-core's rules (`Expedition`, `Masterpiece`, the bots of their parity
// fixtures), each move's result checked against the chain's, so that the week reaches a tier and claims it. Run by
// `scripts/devnet-loop.sh`, which starts the node and deploys first; bun runs it (game-core is TypeScript):
//   bun scripts/signer/devnet-loop.mjs --deployment <devnet.json> [--rpc http://127.0.0.1:5050]
// The players are the node's predeployed accounts 1 (Alice) and 2 (Bob); account 0 is the deployer and owner, and the
// keeper of the events' public steps. Each village enters Matchmaker's pool at its first activated layout, through the
// wiring (`Village` an operator of `Matchmaker`, #1330). One stand-in: the owner sets itself Matchmaker's operator to set
// the players' crowns (the crowns of earlier play, which the assembly test sets as a test shortcut).
// Exit 0 when every step and every claim passed; 1 on the first failure, named.
import { readFileSync } from 'node:fs';
import { Account, RpcProvider, logger, shortString } from 'starknet';
import { Expedition, Masterpiece, OrientationType, PlanType } from '../../packages/game-core/src/index.ts';

logger.setLogLevel('ERROR');

const arg = (name, fallback) => {
  const i = process.argv.indexOf(`--${name}`);
  return i < 0 ? fallback : process.argv[i + 1];
};
const deployment = JSON.parse(readFileSync(arg('deployment'), 'utf8'));
const nodeUrl = arg('rpc', deployment.rpc_url ?? 'http://127.0.0.1:5050');
if (!/^http:\/\/(127\.0\.0\.1|localhost)(:\d+)?(\/|$)/.test(nodeUrl)) throw new Error('devnet-loop: a local node only');
const at = (name) => deployment.contracts[name]?.address;
const economy = Boolean(at('Challenge'));

// The game's contracts, whose calls a transaction's budget counts (the tokens, the faucet, the router, the vault and the
// VRF provider apart, as the assembly test's `is_game`).
const GAME = ['Account', 'Missions', 'Challenge', 'Collection', 'Economy', 'Story', 'Avatar', 'Matchmaker', 'Village', 'Arena',
  'Trial', 'Tournament', 'Guild', 'Voyage', 'Masterpiece', 'Colossus'];
const game = new Set(GAME.map(at).filter(Boolean).map((a) => BigInt(a)));

const CENTER = 0x7fffffff;
const DAY = 86400;
const WEEK = 604800;
const FIRST_MONDAY = 345600;
const KIND_PUZZLE = 1n, KIND_JOUST = 2n, KIND_TOURNAMENT = 3n;
const context = (kind, period, sub) => kind + BigInt(period) * 2n ** 8n + BigInt(sub) * 2n ** 40n;

let id = 0;
async function rpc(method, params) {
  const r = await fetch(nodeUrl, { method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: ++id, method, params }) });
  const j = await r.json();
  if (j.error) throw new Error(`${method}: ${JSON.stringify(j.error).slice(0, 400)}`);
  return j.result;
}

const provider = new RpcProvider({ nodeUrl });
const accounts = await rpc('devnet_getPredeployedAccounts', {});
const signer = (i) => new Account({ provider, address: accounts[i].address, signer: accounts[i].private_key });
const OWNER = signer(0), ALICE = signer(1), BOB = signer(2);
const name = new Map([[BigInt(OWNER.address), 'the keeper'], [BigInt(ALICE.address), 'Alice'], [BigInt(BOB.address), 'Bob']]);

const REPEATED = new Set(['an Expedition move', 'a Masterpiece move', 'a Masterpiece discard', 'open the Expedition', 'open the Masterpiece']);
let failures = 0;
const results = [];
function fail(message) {
  console.log(`FAIL: ${message}`);
  failures += 1;
  throw new Error(message);
}
function check(ok, message) {
  if (!ok) fail(message);
}

const call = (contract, entrypoint, calldata = []) => ({ contractAddress: at(contract), entrypoint, calldata: calldata.map(String) });
async function view(contract, entrypoint, calldata = []) {
  return (await provider.callContract(call(contract, entrypoint, calldata))).map((x) => BigInt(x));
}

// Whether the node would take the call from `who` (its fee estimate passes), and the reason when not.
async function accepted(who, c) {
  try {
    await who.estimateInvokeFee([c], { tip: 0n });
    return { ok: true };
  } catch (e) {
    const text = String(e?.message ?? e);
    const reason = text.match(/'([^']+)'/g)?.map((s) => s.slice(1, -1)).filter((s) => /: /.test(s)).pop();
    return { ok: false, reason: reason ?? text.slice(0, 200) };
  }
}

// The calls between the game's contracts under a call of a trace, at any depth.
function counted(node) {
  let n = 0;
  for (const c of node.calls ?? []) {
    if (c.call_type === 'CALL' && game.has(BigInt(c.contract_address))) n += 1;
    n += counted(c);
  }
  return n;
}

// Sends one call as `who`, waits for it, and with a `budget` asserts the calls its transaction made and prints them.
// Returns the call's first returned felt (a started game's id, for one).
async function send(who, c, label, budget) {
  const { transaction_hash: hash } = await who.execute([c], { tip: 0n });
  const receipt = await provider.waitForTransaction(hash, { retryInterval: 100 });
  if (receipt.execution_status !== 'SUCCEEDED') fail(`${label}: reverted (${receipt.revert_reason?.slice(0, 300)})`);
  const trace = await rpc('starknet_traceTransaction', { transaction_hash: hash });
  const target = trace.execute_invocation.calls[0];
  const returned = target.result?.length ? BigInt(target.result[0]) : 0n;
  if (budget === undefined) return returned;
  const made = counted(target);
  const gas = receipt.execution_resources?.l2_gas ?? '?';
  // A move repeated through the week is printed once (each one is counted and asserted)
  if (!REPEATED.has(label) || !results.some((r) => r.label === label)) {
    console.log(`transaction: ${label}: ${made} calls (budget ${budget}), ${gas} L2 gas, ${name.get(BigInt(who.address))}`);
  }
  results.push({ label, made, budget });
  check(made === budget, `call budget: ${label} made ${made} calls, its budget is ${budget}`);
  return returned;
}

async function now() {
  return Number((await provider.getBlock('latest')).timestamp);
}
async function setTime(time) {
  await rpc('devnet_setTime', { time, generate_block: true });
}
const dayOf = (t) => Math.floor(t / DAY);
const weekOf = (t) => Math.floor((t - FIRST_MONDAY) / WEEK);
const onDay = (week, day, second) => FIRST_MONDAY + week * WEEK + day * DAY + second;

const purse = async (who) => {
  const [cobbles, xp] = await view('Account', 'purse', [who.address]);
  return { cobbles, xp };
};

// Cells around (x, y) within `radius`, nearest first.
function around(x, y, radius) {
  const out = [];
  for (let dx = -radius; dx <= radius; dx++) for (let dy = -radius; dy <= radius; dy++) out.push([x + dx, y + dy]);
  return out.sort((a, b) => Math.abs(a[0] - x) + Math.abs(a[1] - y) - (Math.abs(b[0] - x) + Math.abs(b[1] - y)));
}

// The first call of `candidates` the node takes from `who`, sent with its budget; null when none is.
async function firstAccepted(who, candidates, label, budget) {
  for (const c of candidates) {
    if ((await accepted(who, c)).ok) {
      await send(who, c, label, budget);
      return c;
    }
  }
  return null;
}

// A Trial game's tile in hand built beside the start tile (four cells, four orientations), then a discard: two moves
// that do not end the game, no call each (the Trial's `Orientation` is an enum: North 1 to West 4).
async function trialMoves(who, gameId, kind) {
  const cells = [[CENTER, CENTER + 1], [CENTER + 1, CENTER], [CENTER, CENTER - 1], [CENTER - 1, CENTER]];
  const candidates = cells.flatMap(([x, y]) => [1, 2, 3, 4].map((o) => call('Trial', 'build', [gameId, o, x, y])));
  check(await firstAccepted(who, candidates, `a ${kind} build`, 0), `no ${kind} build accepted beside the start tile`);
  await send(who, call('Trial', 'discard', [gameId]), `a ${kind} discard`, 0);
}

async function openGame(who) {
  return (await view('Trial', 'open_game', [who.address]))[0];
}

// One attack of Alice on Bob, played to its end with the moves the node takes; returns its stars.
async function attack(first) {
  await send(ALICE, call('Matchmaker', 'search'), 'search', undefined);
  const [opponent] = await view('Matchmaker', 'current_match', [ALICE.address]);
  check(opponent === BigInt(BOB.address), `Matchmaker drew ${opponent.toString(16)}, not Bob`);
  await send(ALICE, call('Arena', 'start', [BOB.address]), 'start an attack', first ? 2 : undefined);
  for (let move = 0; ; move++) {
    const [, status, , , target, , size, played, , score, stars] = await view('Arena', 'attack', [ALICE.address]);
    if (played >= size) return { stars: Number(stars), score, target };
    const last = played + 1n === size;
    const label = last ? 'end of an attack' : 'an attack move';
    const budget = first ? (last ? 3 : 0) : undefined;
    const candidates = around(CENTER, CENTER, 3).flatMap(([x, y]) => [1, 2, 3, 4].map((o) => call('Arena', 'play', [0, o, x, y])));
    if (!(await firstAccepted(ALICE, candidates, label, budget))) {
      await send(ALICE, call('Arena', 'play', [1, 1, CENTER, CENTER]), `${label} (a discard)`, budget);
    }
    check(move < 40, `attack ${status}: no end after 40 moves`);
  }
}

async function main() {
  console.log(`== the loop on ${nodeUrl}, ${economy ? 'with' : 'without'} the economy`);
  const owner = OWNER.address;
  // 1. Found a village (Alice, and Bob her opponent)
  await send(ALICE, call('Account', 'found'), 'found', 0);
  await send(BOB, call('Account', 'found'), 'found', undefined);
  // 2. Save a layout and activate it: each player's Town Hall alone. The first activation joins the village to
  // Matchmaker's pool (#1330), a later one makes no call
  await send(ALICE, call('Village', 'save_layout', [0, 0]), 'save a layout', 1);
  await send(ALICE, call('Village', 'activate_layout', [0]), 'activate the first layout', 1);
  await send(ALICE, call('Village', 'activate_layout', [0]), 'activate a layout', 0);
  await send(BOB, call('Village', 'save_layout', [0, 0]), 'save a layout', undefined);
  await send(BOB, call('Village', 'activate_layout', [0]), 'activate the first layout', undefined);
  for (const who of [ALICE, BOB]) {
    const [status] = await view('Matchmaker', 'village', [who.address]);
    check(BigInt(status) === 1n, `${name.get(BigInt(who.address))} not in the pool after the first activation`);
  }
  // 3. Attack. Stand-in: the owner, Matchmaker's operator, sets the crowns
  await send(OWNER, call('Matchmaker', 'set_operator', [owner, 1]), 'set the operator', undefined);
  // The initial shields (3 days) are down; both at 1,000 crowns
  await setTime((await now()) + 3 * DAY + 3600);
  await send(OWNER, call('Matchmaker', 'release_shields', [10]), 'release the shields', undefined);
  const crowns = async (n) => {
    await send(OWNER, call('Matchmaker', 'set_crowns', [ALICE.address, n]), 'set crowns', undefined);
    await send(OWNER, call('Matchmaker', 'set_crowns', [BOB.address, n]), 'set crowns', undefined);
  };
  await crowns(1000);
  const day = dayOf(await now());
  const first = await attack(true);
  console.log(`   the attack: score ${first.score} against ${first.target}, ${first.stars} star(s)`);
  check(first.stars === 3, `the attack made ${first.stars} star(s), not 3`);
  check((await purse(ALICE)).xp === 20n, 'no attack XP');
  // 4. Open the chest the attack granted, and claim a plan of it
  await send(ALICE, call('Account', 'open_chest'), 'open a chest', 0);
  await send(ALICE, call('Account', 'claim_chest', [0]), 'claim a chest', 0);
  // 7. The day's milestone: the attack completed the deployment's PvP dailies (quests.json)
  let before = (await purse(ALICE)).cobbles;
  await send(ALICE, call('Missions', 'claim_milestone', [1, day, 0]), 'claim a milestone', 1);
  check((await purse(ALICE)).cobbles === before + 10n, 'no milestone Cobbles');
  // 7b. With the economy, a quest: a paid game of the Challenge (its Daily Run, quest 1: a paid game a day), surrendered,
  // then the quest's Cobbles claimed
  if (economy) {
    const usdc = 2_000_000; // 2 USDC (6 decimals): a stake 1 game
    await send(ALICE, call('Faucet', 'mint', [ALICE.address, usdc, 0]), 'mint test USDC', undefined);
    await send(ALICE, call('Faucet', 'approve', [at('Challenge'), usdc, 0]), 'approve the Challenge', undefined);
    const paid = await send(ALICE, call('Challenge', 'spawn', [1, 0, 0, 0]), 'a paid Challenge game', undefined);
    await send(ALICE, call('Challenge', 'surrender', [paid]), 'end a paid Challenge game', undefined);
    before = (await purse(ALICE)).cobbles;
    await send(ALICE, call('Missions', 'claim_quest', [1, day]), 'claim a quest', 1);
    check((await purse(ALICE)).cobbles === before + 5n, 'no quest Cobbles');
  }
  // 8. The Puzzle: the day's game started, a build and a discard, ended
  await send(ALICE, call('Trial', 'start', [context(KIND_PUZZLE, day, 0)]), 'start a Puzzle game', 0);
  const puzzle = await openGame(ALICE);
  await trialMoves(ALICE, puzzle, 'Puzzle');
  await send(ALICE, call('Trial', 'surrender', [puzzle]), 'end a Puzzle game', 0);
  // More attacks, Bob's shield (8 hours) down each time, to the XP of level 3 (300): level 2 (100) for the Town Hall's
  // upgrade and a guild, level 3 for the Expedition's claim. Each three-star attack is worth 20
  for (let n = 2; (await purse(ALICE)).xp < 300n; n++) {
    check(n <= 20, 'level 3 not reached after 19 attacks');
    await setTime((await now()) + 8 * 3600 + 60);
    await send(OWNER, call('Matchmaker', 'release_shields', [10]), 'release the shields', undefined);
    await crowns(1000);
    const a = await attack(false);
    console.log(`   attack ${n}: ${a.stars} star(s), Alice at ${(await purse(ALICE)).xp} XP`);
  }
  // The Puzzle's day is over: Alice, its only player, claims it
  if (dayOf(await now()) <= day) await setTime((dayOf(await now()) + 1) * DAY + 100);
  before = (await purse(ALICE)).cobbles;
  await send(ALICE, call('Trial', 'claim', [1, day]), 'claim the Puzzle', 1);
  check((await purse(ALICE)).cobbles === before + 250n, 'no Puzzle Cobbles');
  // 5. Buy a tile of today's shop (slot 0), at its rarity's price
  const today = dayOf(await now());
  const buys = [10, 20, 50].map((price) => call('Account', 'buy_tile', [today, 0, price]));
  check(await firstAccepted(ALICE, buys, 'buy a tile', 0), 'no price of the shop accepted');
  // 5b. Buy the second layout slot (100 Cobbles)
  before = (await purse(ALICE)).cobbles;
  await send(ALICE, call('Account', 'buy_layout_slot', [1, 100]), 'buy a layout slot', 0);
  check((await purse(ALICE)).cobbles === before - 100n, 'the layout slot did not cost 100 Cobbles');
  // 6. Upgrade the Town Hall (level 1 to 2: player level 2, 40 Cobbles)
  await send(ALICE, call('Account', 'upgrade_town_hall', [40]), 'upgrade the Town Hall', 0);

  // 9. The weekly events, from a Monday: the first week of the crowned wonder (week % 4 == 2), the Masterpiece's kind a
  // whole week of play crowns most often (its parity fixture's bot: 8 weeks of 8; a forest's never)
  let week = weekOf(await now()) + 1;
  while (week % 4 !== 2) week += 1;
  await setTime(onDay(week, 0, 100));
  console.log(`== week ${week}`);
  await crowns(2000);
  await send(ALICE, call('Tournament', 'register'), 'register to the Tournament', 1);
  await send(BOB, call('Tournament', 'register'), 'register to the Tournament', undefined);
  const alpha = shortString.encodeShortString('Alpha');
  await send(ALICE, call('Guild', 'create', [alpha, 0x08000000, 1, 0, 0]), 'create a guild', 1);
  const [guildId] = await view('Guild', 'guild_of_name', [alpha]);
  await send(BOB, call('Guild', 'join', [guildId]), 'join a guild', undefined);
  await send(ALICE, call('Guild', 'register', [guildId]), 'register to the Joust', 0);
  await playColossus(week);
  // Every day of the week: the Expedition's and the Masterpiece's tiles; Tuesday the Tournament's draw, Friday the
  // Joust's pairing, Saturday Alice's Joust game, Sunday the Tournament's final (each player's game)
  const voyage = expeditionBoard(week);
  const work = masterpieceBoard(week);
  for (let d = 0; d < 7; d++) {
    if (d > 0) await setTime(onDay(week, d, 100));
    await voyage.day(d);
    await work.day(d);
    if (d === 1) await send(OWNER, call('Tournament', 'draw', [week]), 'draw the Tournament', 0);
    if (d === 4) await send(OWNER, call('Guild', 'pair', [week]), 'pair the Joust', 0);
    if (d === 5) {
      const g = await send(ALICE, call('Trial', 'start', [context(KIND_JOUST, week, 5)]), 'start a Joust game', 1);
      await trialMoves(ALICE, g, 'Joust');
      await send(ALICE, call('Trial', 'surrender', [g]), 'end a Joust game', 1);
    }
    if (d === 6) {
      let g = await send(ALICE, call('Trial', 'start', [context(KIND_TOURNAMENT, week, 6)]), 'start a Tournament game', 1);
      await trialMoves(ALICE, g, 'Tournament');
      await send(ALICE, call('Trial', 'surrender', [g]), 'end a Tournament game', 1);
      // Bob takes ten minutes over his game: at equal scores the shorter game wins the duel (`tournament::rules::beats`),
      // so Alice is the champion
      g = await send(BOB, call('Trial', 'start', [context(KIND_TOURNAMENT, week, 6)]), 'start a Tournament game', undefined);
      await setTime((await now()) + 600);
      await send(BOB, call('Trial', 'surrender', [g]), 'end a Tournament game', undefined);
    }
  }
  console.log(`   the Expedition: ${voyage.summary()}`);
  console.log(`   the Masterpiece: ${work.summary()}`);

  // The next Monday: every claim, each one required to pay, checked against Alice's purse
  await setTime(onDay(week + 1, 0, 100));
  const claim = async (contract, entrypoint, calldata, label) => {
    const c = call(contract, entrypoint, calldata);
    const taken = await accepted(ALICE, c);
    check(taken.ok, `${label} refused: ${taken.reason}`);
    const b = (await purse(ALICE)).cobbles;
    await send(ALICE, c, label, 1);
    const won = (await purse(ALICE)).cobbles - b;
    check(won > 0n, `${label}: no Cobbles`);
    console.log(`   ${label}: +${won} Cobbles`);
    return won;
  };
  check((await claim('Tournament', 'claim', [week], 'claim the Tournament')) === 300n, 'the Tournament did not pay 300');
  await send(OWNER, call('Guild', 'settle', [week, guildId]), 'settle the Joust', 0);
  await claim('Guild', 'claim', [week], 'claim the Joust');
  await claim('Colossus', 'claim', [1, week], 'claim the Colossus');
  await claim('Voyage', 'claim', [week], 'claim the Expedition');
  await claim('Masterpiece', 'claim', [week], 'claim the Masterpiece');
  const repeated = [...REPEATED].map((label) => [label, results.filter((r) => r.label === label).length]).filter(([, n]) => n > 1);
  console.log(`   repeated, each within its budget: ${repeated.map(([label, n]) => `${label} x${n}`).join(', ')}`);
  console.log(`== the loop passed: ${results.length} transactions within their call budgets, every claim paid`);
}

// The Colossus of the week, on Monday: opened, its 13 boards raised by the two players, then the tile of Alice's hand
// that lays the most stones on board 1 (each placement simulated by the node).
async function playColossus(week) {
  await send(ALICE, call('Colossus', 'open', [week]), 'open the Colossus', 0);
  for (let b = 0; b <= 12; b++) {
    await send(b % 2 ? ALICE : BOB, call('Colossus', 'raise', [week, b]), 'raise a Colossus board', b === 1 ? 0 : undefined);
  }
  // The board's empty cells beside a laid one (8 by 8, row by row): a tile needs a neighbour
  const grid = (await view('Colossus', 'cells', [week, 1])).slice(1);
  const laid = (x, y) => x >= 0 && x < 8 && y >= 0 && y < 8 && grid[y * 8 + x] !== 0n;
  const holes = [...grid.keys()].filter((i) => grid[i] === 0n)
    .filter((i) => [[1, 0], [-1, 0], [0, 1], [0, -1]].some(([dx, dy]) => laid((i % 8) + dx, Math.floor(i / 8) + dy)));
  const hand = (await view('Colossus', 'hand', [ALICE.address, week, 0])).slice(1);
  let best = null;
  for (const cell of holes) {
    for (let card = 0; card < hand.length; card++) {
      for (const o of [1, 2, 3, 4]) {
        const c = call('Colossus', 'place', [1, card, o, cell % 8, Math.floor(cell / 8)]);
        const stones = await simulated(ALICE, c);
        if (stones !== null && (best === null || stones > best.stones)) best = { c, stones };
      }
    }
  }
  check(best, 'no Colossus tile accepted on board 1');
  await send(ALICE, best.c, 'a Colossus tile', 0);
  console.log(`   the Colossus: a tile on board 1, ${best.stones} stone(s)`);
}

// game-core's plan and orientation codes are the contracts' (their places in these lists).
const PLANS = Object.values(PlanType);
const ORIENTATIONS = Object.values(OrientationType);
// The plan code of card `card` of a packed bag (`ration::rules::plan_of`): 5 bits a card, 25 in each 128-bit half.
const planOf = (bag, card) => Number(card < 25 ? (bag >> BigInt(5 * card)) & 31n : (bag >> BigInt(128 + 5 * (card - 25))) & 31n);

// Alice's Expedition of `week`, played day by day on a copy kept by game-core's `Expedition`: its draw order grows with
// the chain's draws (the cards a day brings, in card order: cards of one plan are alike), and each chain card is the
// copy's card of the same place. A move is the bot of `expedition-fixture.ts`: of every card and legal placement, the
// most points and bonuses, then the nearest an objective not done; the chain's total after it must be the copy's.
function expeditionBoard(week) {
  const order = [];
  const chainCard = [];
  const board = new Expedition(week, 0n, order);
  let seen = 0n;
  let moves = 0;
  return {
    async day(d) {
      await send(ALICE, call('Voyage', 'open', [week]), 'open the Expedition', 0);
      const [bag] = await view('Voyage', 'bag', [week]);
      const [, , hand] = await view('Voyage', 'board', [ALICE.address, week]);
      for (let c = 0; c < 64; c++) {
        const bit = 1n << BigInt(c);
        if (hand & bit && !(seen & bit)) {
          seen |= bit;
          order.push(PLANS[planOf(bag, c)]);
          chainCard.push(c);
        }
      }
      board.draw(d);
      const held = [...Array(64).keys()].filter((c) => (hand >> BigInt(c)) & 1n).length;
      check(board.hand.length === held, `the Expedition's copy holds ${board.hand.length} cards, the chain ${held}`);
      for (let move = expeditionMove(board); move; move = expeditionMove(board)) {
        const { card, placement: p } = move;
        const o = ORIENTATIONS.indexOf(p.orientation);
        const total = await send(ALICE, call('Voyage', 'play', [chainCard[card], o, p.x + CENTER, p.y + CENTER]), 'an Expedition move', 0);
        board.build(card, p);
        moves += 1;
        check(Number(total) === board.score, `the Expedition's total is ${total} on the chain, ${board.score} on its copy`);
      }
    },
    summary: () => `${moves} tiles laid over the week, a total of ${board.score} (objectives done: ${board.done.join(', ') || 'none'}); the first tier is 4,000`,
  };
}

function expeditionMove(board) {
  // The empty cells round the landmark's tiles while it is not done, else the sites of the objectives not done
  const open = board.objectives().filter((o) => !o.done);
  const landmark = open.find((o) => o.id === 'landmark');
  const near = (tiles) => tiles.flatMap((t) => [-1, 0, 1].flatMap((dx) => [-1, 0, 1].map((dy) => ({ x: t.x + dx, y: t.y + dy }))))
    .filter((c) => board.rules.tileAt(c.x, c.y) === null);
  const targets = landmark
    ? near(board.map.sites.filter((s) => landmark.sites.includes(s.id)).flatMap((s) => s.tiles))
    : open.flatMap((o) => board.map.sites.filter((s) => o.sites.includes(s.id)).flatMap((s) => s.tiles));
  let pick = null;
  let value = -Infinity;
  for (const held of board.hand) {
    for (const placement of board.legalPlacements(held.plan)) {
      const move = board.clone().build(held.card, placement);
      const distance = targets.length === 0 ? 0 : Math.min(...targets.map((t) => Math.abs(t.x - placement.x) + Math.abs(t.y - placement.y)));
      const score = move.points - 40 * distance;
      if (score > value) {
        value = score;
        pick = { card: held.card, placement };
      }
    }
  }
  return pick;
}

// Alice's Masterpiece of `week`, every card of each day played on a copy kept by game-core's `Masterpiece`: the copy's
// order grows with the chain's card in hand (`hand - 1`: day `card / 12`, its plan in that day's cards). A move is the
// bot of `masterpiece-fixture.ts`: the most points of the masterpiece, then the open structure worth the most; a card
// that fits nowhere is discarded. The chain's score after each must be the copy's.
function masterpieceBoard(week) {
  const order = [];
  const board = new Masterpiece(week, 0n, order);
  let laid = 0;
  let discarded = 0;
  return {
    async day() {
      await send(ALICE, call('Masterpiece', 'open', [week]), 'open the Masterpiece', 0);
      for (;;) {
        const [, , , hand] = await view('Masterpiece', 'board', [ALICE.address, week]);
        if (hand === 0n) break;
        const card = Number(hand) - 1;
        const [cards] = await view('Masterpiece', 'cards', [week, Math.floor(card / 12)]);
        order.push(PLANS[planOf(cards, card % 12)]);
        const p = masterpieceMove(board);
        let score;
        if (p) {
          score = await send(ALICE, call('Masterpiece', 'play', [ORIENTATIONS.indexOf(p.orientation), p.x + CENTER, p.y + CENTER]), 'a Masterpiece move', 0);
          board.build(p);
          laid += 1;
        } else {
          score = await send(ALICE, call('Masterpiece', 'play', [0, 0, 0]), 'a Masterpiece discard', 0);
          board.discard();
          discarded += 1;
        }
        check(Number(score) === board.score, `the Masterpiece's score is ${score} on the chain, ${board.score} on its copy`);
      }
    },
    summary: () => {
      const piece = board.piece();
      return `${laid} tiles laid, ${discarded} discarded; its masterpiece ${piece ? `${piece.size} tiles, ${piece.points} points` : 'none'} (counted from 8), a score of ${board.score}`;
    },
  };
}

function masterpieceMove(board) {
  let found = null;
  let value = -1;
  for (const placement of board.legalPlacements()) {
    const next = board.clone();
    next.build(placement);
    const v = 2 * (next.piece()?.points ?? 0) + (next.prospect()?.worth ?? 0);
    if (v > value) {
      value = v;
      found = placement;
    }
  }
  return found;
}

// The value a call would return from `who` (its first felt), or null when the node refuses it.
async function simulated(who, c) {
  try {
    const { simulated_transactions: [sim] } = await who.simulateTransaction([{ type: 'INVOKE', payload: [c] }], { skipValidate: true, tip: 0n });
    const inv = sim.transaction_trace.execute_invocation;
    if (!inv || inv.revert_reason) return null;
    return Number(BigInt(inv.calls[0].result[0] ?? 0));
  } catch {
    return null;
  }
}

try {
  await main();
} catch (e) {
  if (!failures) console.log(`FAIL: ${e?.stack ?? e}`);
  process.exit(1);
}
