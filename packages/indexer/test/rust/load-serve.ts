// The load measure's TypeScript side (#1226, scripts/services/load.sh): the player.json scenario replayed, 2,000
// synthetic players with one finished game each on day 11 added, the database saved to argv[2] (VACUUM INTO) for the Rust side, then served (no rate limit).
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import type { AddressInfo } from "node:net";
import { serve } from "../../src/server.ts";
import { replay, type Scenario } from "../../src/testing/scenario.ts";

const out = process.argv[2]!;
const file = resolve(import.meta.dirname, "../../../../services/crates/indexer/tests/differential/player.json");
const scenario = JSON.parse(readFileSync(file, "utf8")) as Scenario;
const { indexer } = await replay(scenario);
const db = (indexer.store as unknown as { db: import("node:sqlite").DatabaseSync }).db;
const pad = (n: number) => "0x" + n.toString(16).padStart(64, "0");
db.exec("BEGIN");
const player = db.prepare("INSERT INTO players (player_id, created_block, created_time) VALUES (?, 2, 1003000)");
const game = db.prepare(
  "INSERT INTO games (contract, game_id, player_id, mode, spawn_day, start_time, price, spawned_block, over, score, day_id, end_time, over_block, over_tx, over_idx, token_id) VALUES ('challenge', ?, ?, 1, 11, 1003000, ?, 2, 1, ?, 11, 1010000, 4, ?, 0, NULL)",
);
for (let i = 0; i < 2000; i++) {
  const id = pad(0x10000 + i);
  player.run(id);
  game.run(1000 + i, id, pad(0), (i * 7919) % 2000, 10 + i);
}
db.exec("COMMIT");
db.exec(`VACUUM INTO '${out}'`);
const server = serve(indexer, { rateLimit: { rate: 0, burst: 20 } });
server.listen(Number(process.argv[3] ?? 0), "127.0.0.1", () => {
  console.log(`listening ${(server.address() as AddressInfo).port} head ${indexer.served?.number}`);
});
