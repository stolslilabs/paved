// Generates `contracts/fixtures/attack.json` (#1190, B6): the attack of PvP v2 as game-core rules it (`rules/attack.ts`), for the
// contracts' `paved::tests::arena` and game-core's `__tests__/attack-parity.test.ts`, which both read it. Three kinds of case:
// - `decks`: a deck from a random word: `[seed, slots, n, plans x n, size, deck x size]`, the random being `Poseidon(seed)` (a
//   JSON number holds no felt); slots 0 is an NPC level's deck (its plans shuffled, no extras);
// - `stars`: `[score, target, stars]`, round each threshold;
// - `attacks`: an attack played on the engine round the Town Hall: `[target, size, deck x size, (discard, orientation, x + ORIGIN,
//   y + ORIGIN, score) x size, stars]`, each move the first legal cell and orientation of the tile in hand (a discard when none, and
//   every fifth tile), the running score after it.
// Deterministic: run it again and the file is the same.
//
//   cd packages/game-core && bun scripts/attack-fixture.ts

import { writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { poseidon } from "../src/engine/draw";
import { attackDeck, attackDeckSize, attackStars, QueuedAttack } from "../src/rules/attack";
import { layoutScore } from "../src/rules/free-village";
import { STARTER_LAYOUTS } from "../src/rules/starters";
import { townHallSlots } from "../src/rules/town-hall";

/** The bias of a coordinate on chain (`paved::village::packing::ORIGIN`). */
export const ORIGIN = 64;

/** The random word of a case's seed: `Poseidon(seed)`, as the contract's test computes it. */
export const randomOf = (seed: number): bigint => poseidon(seed);

/** An attack on `deck`, played as the fixture plays it: the moves and the running score after each. */
export function playAttack(deck: readonly number[]): number[] {
  const attack = new QueuedAttack(deck);
  const out: number[] = [];
  while (!attack.over) {
    const index = attack.played;
    const cells = index % 5 === 4 ? [] : attack.slots();
    const cell = cells[0];
    if (cell === undefined) {
      attack.apply({ discard: true });
      out.push(1, 0, 0, 0, attack.score);
      continue;
    }
    const orientation = attack.orientations(cell)[0]!;
    attack.apply({ discard: false, orientation, cell });
    out.push(0, orientation, cell.x + ORIGIN, cell.y + ORIGIN, attack.score);
  }
  return out;
}

if (import.meta.main) {
  const decks: number[][] = [];
  const addDeck = (seed: number, slots: number, plans: readonly number[]): void => {
    const deck = attackDeck(plans, slots, randomOf(seed));
    decks.push([seed, slots, plans.length, ...plans, deck.length, ...deck]);
  };
  // A village's: the starters at level 1, the Town Hall alone at each level, an NPC level's plans (no slots)
  STARTER_LAYOUTS.slice(0, 8).forEach((layout, i) => addDeck(i + 1, townHallSlots(1), layout.map((t) => t.plan)));
  for (let level = 1; level <= 10; level++) addDeck(100 + level, townHallSlots(level), []);
  addDeck(200, 0, [17, 17]);
  addDeck(201, 0, [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19]);
  addDeck(202, 0, []);

  const stars: number[][] = [];
  for (const target of [0, 1, 7, 100, 1001, 2854]) {
    for (const percent of [0, 79, 80, 89, 90, 99, 100, 150]) {
      for (const delta of [-1, 0, 1]) {
        const score = Math.max(0, Math.floor((percent * target) / 100) + delta);
        stars.push([score, target, attackStars(score, target)]);
      }
    }
  }

  const attacks: number[][] = [];
  STARTER_LAYOUTS.slice(6, 12).forEach((layout, i) => {
    const deck = attackDeck(
      layout.map((t) => t.plan),
      townHallSlots(1),
      randomOf(i + 7),
    );
    const moves = playAttack(deck);
    const score = moves[moves.length - 1] ?? 0;
    // The village's score, or (every other case) a target the attack reaches, so the stars vary
    const target = i % 2 === 0 ? layoutScore(layout) : Math.ceil((score * 100) / [85, 95, 100][(i - 1) / 2]!);
    attacks.push([target, deck.length, ...deck, ...moves, attackStars(score, target)]);
  });

  const out = resolve(dirname(fileURLToPath(import.meta.url)), "../../../contracts/fixtures/attack.json");
  const block = (rows: number[][]): string => rows.map((r) => `    [${r.join(", ")}]`).join(",\n");
  const lines = [
    "{",
    '  "version": 1,',
    `  "origin": ${ORIGIN},`,
    `  "deck_percent": ${attackDeckSize(100)},`,
    '  "decks": [',
    `${block(decks)}`,
    "  ],",
    '  "stars": [',
    `${block(stars)}`,
    "  ],",
    '  "attacks": [',
    `${block(attacks)}`,
    "  ]",
    "}",
    "",
  ];
  writeFileSync(out, lines.join("\n"));
  console.log(`${decks.length} decks, ${stars.length} stars, ${attacks.length} attacks`);
}
