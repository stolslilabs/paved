#!/usr/bin/env bash
# The load measure of #1226: the read API of the TypeScript indexer, then the Rust one, over the same database (the
# player.json scenario and 2,000 synthetic players with a game each on day 11). One server at a time on cores 4-5, the
# client (examples/load_client.rs) on cores 6-7, 16 connections kept alive. Cold: one pass over 2,000 distinct targets
# (a fresh server, so every answer is read); warm: 20 s on one target. Needs taskset, Node 24 and cargo.
# `scripts/services/load.sh [<work folder>]` (default: a new temporary folder).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WORK=${1:-$(mktemp -d)}
PORT=${PAVED_LOAD_PORT:-18901}
(cd "$ROOT/services" && cargo build --release --locked -p paved-indexer --example load_serve --example load_client)
BIN=$ROOT/services/target/release/examples
pad() { printf '0x%064x' "$1"; }
: > "$WORK/players-cold.txt"; : > "$WORK/board-cold.txt"
for i in $(seq 0 1999); do
  echo "/v1/players/$(pad $((0x10000 + i)))" >> "$WORK/players-cold.txt"
  echo "/v1/tournaments/11/leaderboard?limit=$((20 + i % 81))&offset=$i" >> "$WORK/board-cold.txt"
done
echo "/v1/players/$(pad 0xa1)" > "$WORK/players-warm.txt"
echo "/v1/tournaments/11/leaderboard" > "$WORK/board-warm.txt"
run() { # side
  for kind in players board; do
    echo "$1 $kind cold: $(taskset -c 6,7 "$BIN/load_client" "127.0.0.1:$PORT" 0 16 "$WORK/$kind-cold.txt")"
  done
  for kind in players board; do
    echo "$1 $kind warm: $(taskset -c 6,7 "$BIN/load_client" "127.0.0.1:$PORT" 20 16 "$WORK/$kind-warm.txt")"
  done
}
wait_for() { until grep -q listening "$1"; do sleep 0.2; done; }
date -u; uptime
rm -f "$WORK/db.sqlite"
(cd "$ROOT/packages/indexer" && exec taskset -c 4,5 node test/rust/load-serve.ts "$WORK/db.sqlite" "$PORT") > "$WORK/ts.log" 2>&1 &
SERVER=$!
wait_for "$WORK/ts.log"
run typescript
kill $SERVER; wait $SERVER 2>/dev/null || true
taskset -c 4,5 "$BIN/load_serve" "$WORK/db.sqlite" "$PORT" > "$WORK/rust.log" 2>&1 &
SERVER=$!
wait_for "$WORK/rust.log"
run rust
kill $SERVER; wait $SERVER 2>/dev/null || true
uptime
