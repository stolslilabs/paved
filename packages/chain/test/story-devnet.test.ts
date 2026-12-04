/**
 * Story on a local devnet (#1192), through the client's own code (`PavedWriter.submitStoryRun`, `RpcGameViews`'s Story and
 * level views), no browser: a player plays the whole Tutorial campaign on its stored best lines (game-core's plan), then the
 * first level of Open Country, which the finished Tutorial opens. Each run's `RunSubmitted` carries the stars' spoils (5 XP a
 * new star, the level's chest on its first 3 stars: basic in the first half, rare after, epic for the last), the progress is
 * read back from `Story`, the XP from `Account`, and a run that gains no star grants nothing. On demand only: `PAVED_E2E=1`.
 *
 * It does not start anything (`devnet/devnet.ts`): a fresh node and `scripts/deploy.sh devnet` (or `--unmerged`, with
 * `E2E_DEPLOYMENT` naming the file it wrote). The player is the predeployed account 4 (0 is the deployer, 1 to 3 the e2e's).
 */
import { CAMPAIGNS, CENTER, OrientationType, decodeLine, storyChestRank, CHEST_RANKS, type StoryLevel } from "@paved/game-core";
import { beforeAll, describe, expect, test } from "vitest";
import { createCodecs } from "../src/abis";
import { PavedClient, type PavedRpc } from "../src/paved-client";
import { storyRunOf, type StoryMoveArg } from "../src/story";
import { RpcGameViews } from "../src/views";
import type { PavedWriter } from "../src/writer";
import { connectDevnet, type Devnet } from "./devnet/devnet";

const enabled = process.env.PAVED_E2E === "1";
const ORIENTATIONS = Object.values(OrientationType);

/** A level's stored line as `submit_run` takes it: the chain's coordinates, the orientation's code. */
function movesOf(level: StoryLevel): StoryMoveArg[] {
  return decodeLine(level.line).map((m) =>
    m.action === "discard"
      ? { discard: true, orientation: 0, x: 0, y: 0 }
      : { discard: false, orientation: ORIENTATIONS.indexOf(m.placement.orientation), x: CENTER + m.placement.x, y: CENTER + m.placement.y },
  );
}

describe.skipIf(!enabled)("Story on devnet (#1192)", () => {
  let devnet: Devnet;
  let writer: PavedWriter;
  let views: RpcGameViews;
  let player: string;

  beforeAll(async () => {
    devnet = await connectDevnet();
    const me = devnet.accounts[4]!;
    player = me.address;
    const client = new PavedClient(devnet.deployment, devnet.provider as unknown as PavedRpc);
    writer = client.writer(me.account, { tip: 0n });
    views = new RpcGameViews(devnet.provider as unknown as PavedRpc, devnet.deployment, createCodecs());
    expect(devnet.deployment.addresses.Story).not.toBe("");
  });

  test("the Tutorial, level by level: 3 stars each, 15 XP and the level's chest, the progress read from the chain", async () => {
    const tutorial = CAMPAIGNS[0]!;
    let xp = (await views.playerLevel(player)).xp;
    for (const level of tutorial.levels) {
      const result = storyRunOf((await writer.submitStoryRun({ campaignId: tutorial.id, levelIndex: level.id, moves: movesOf(level) })).events);
      const rank = storyChestRank(level.id, tutorial.levels.length, 0, 3);
      expect(result, `1-${level.id}`).toEqual({ score: level.target, stars: 3, bestStars: 3, gained: 3, xp: 15, chest: CHEST_RANKS.indexOf(rank!) + 1 });
      xp += 15;
      expect((await views.playerLevel(player)).xp).toBe(xp);
    }
    const progress = await views.storyProgress(player, tutorial.id, tutorial.levels.length);
    expect(progress).toEqual({ stars: tutorial.levels.map(() => 3), total: 36 });
    expect(await views.storyBestScore(player, 1, 12)).toBe(tutorial.levels[11]!.target);
  }, 300_000);

  test("a run that gains no star grants nothing", async () => {
    const level = CAMPAIGNS[0]!.levels[0]!;
    const before = (await views.playerLevel(player)).xp;
    const result = storyRunOf((await writer.submitStoryRun({ campaignId: 1, levelIndex: 1, moves: movesOf(level) })).events);
    expect(result).toMatchObject({ stars: 3, gained: 0, xp: 0, chest: 0 });
    expect((await views.playerLevel(player)).xp).toBe(before);
  }, 60_000);

  test("Open Country opens on the finished Tutorial; a level after an unfinished one is refused", async () => {
    const open = CAMPAIGNS[1]!;
    const first = open.levels[0]!;
    const result = storyRunOf((await writer.submitStoryRun({ campaignId: open.id, levelIndex: 1, moves: movesOf(first) })).events);
    expect(result).toMatchObject({ score: first.target, stars: 3, gained: 3, xp: 15, chest: 1 });
    await expect(writer.submitStoryRun({ campaignId: open.id, levelIndex: 3, moves: movesOf(open.levels[2]!) })).rejects.toThrow(/level locked/);
    expect((await views.storyProgress(player, open.id, open.levels.length)).stars.slice(0, 2)).toEqual([3, 0]);
  }, 120_000);
});
