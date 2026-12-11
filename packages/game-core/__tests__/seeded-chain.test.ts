import { describe, expect, it } from "vitest";
import { CENTER, OrientationType, SeededChallenge, type SeededMove } from "../src";

// A game on chain (`Trial`, #1329) on the device: its spawn is its seed's, as a seeded game's, and every later tile the VRF's, which
// the device learns from the chain (`supplyDrawn`). A seeded game stands for the chain here: its plans are the chain's draws.

const ORIENTATIONS = Object.values(OrientationType);
const SEED = 0x5eed_c0ffeen;
const PLAYER = 0x5f1n;
const DECK = 0xdec_5eedn;

/** The first legal build of `game`'s hand, or a discard. */
function firstMove(game: SeededChallenge): SeededMove {
  const hand = game.rules.hand!;
  const [first] = game.rules.legalPlacements(hand.plan);
  return first ? { kind: "build", orientation: ORIENTATIONS.indexOf(first.orientation), x: CENTER + first.x, y: CENTER + first.y } : { kind: "discard" };
}

/** What the chain names after a move: the tile in hand and the next two, as (id, plan code). */
const drawnOf = (game: SeededChallenge): [number, number][] => {
  const view = game.view();
  const draw = game.draw();
  return [
    [view.tileId, view.plan],
    [view.tileId + 1, draw.next],
    [view.tileId + 2, draw.after],
  ];
};

describe("a game on chain on the device (#1329)", () => {
  it("draws only what the chain names: its spawn is the seed's, a later tile waits for the chain", () => {
    const chain = new SeededChallenge(SEED, PLAYER, DECK);
    const device = new SeededChallenge(SEED, PLAYER, DECK, undefined, []);
    expect(device.tiles()).toEqual(chain.tiles());
    expect(device.draw()).toEqual(chain.draw());

    for (let n = 0; n < 12 && !chain.over; n += 1) {
      const move = firstMove(device);
      expect(move).toEqual(firstMove(chain));
      const own = chain.play(move);
      expect(device.play(move)).toEqual(own);
      // The tile after the queue is the VRF's: none until the chain answers, then the chain's
      if (!device.over && chain.draw().after !== 0) expect(device.draw().after).toBe(0);
      device.supplyDrawn(drawnOf(chain));
      expect(device.view()).toEqual(chain.view());
      expect(device.tiles()).toEqual(chain.tiles());
    }
  });

  it("replays a game on chain from its moves and its plans; a seeded game takes none", () => {
    const chain = new SeededChallenge(SEED, PLAYER, DECK);
    const moves: SeededMove[] = [];
    const drawn: [number, number][] = [];
    for (let n = 0; n < 8; n += 1) {
      const move = firstMove(chain);
      chain.play(move);
      moves.push(move);
      drawn.push(...drawnOf(chain));
    }
    const replayed = SeededChallenge.replay(SEED, PLAYER, moves, DECK, undefined, drawn);
    expect(replayed.view()).toEqual(chain.view());
    expect(() => new SeededChallenge(SEED, PLAYER, DECK).supplyDrawn([])).toThrow(/its seed's/);
  });
});
