#!/usr/bin/env bash
# The player's loop on a fresh devnet, from one command (#1200, D1): starts starknet-devnet on a free local port, deploys
# the whole set on it (scripts/deploy.sh devnet --unmerged, the working tree, its file in a folder removed at the end), plays the loop on it with real transactions
# (scripts/signer/devnet-loop.mjs: found, layout, attacks, chest, milestone, Puzzle, tile, Town Hall, then a week of the
# Tournament, the Joust, the Expedition, the Masterpiece and the Colossus with the node's clock moved, every claim, each
# transaction's calls against its budget), then stops the node. Exit 0 when the deployment and the loop passed.
#   scripts/devnet-loop.sh [--no-economy] [--port <port>]
# Needs what scripts/deploy.sh devnet needs, starknet-devnet (STARKNET_DEVNET, default the asdf 0.10.0 binary, else the
# PATH's), scripts/signer installed (`npm ci` there), bun and the root's packages (`bun install`: game-core's rules play
# the Expedition and the Masterpiece).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORT=5051
FLAGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-economy) FLAGS+=(--no-economy); shift ;;
    --port) PORT="$2"; shift 2 ;;
    *) echo "devnet-loop.sh: unknown argument $1" >&2; exit 2 ;;
  esac
done
DEVNET="${STARKNET_DEVNET:-$HOME/.asdf/installs/starknet-devnet/0.10.0/bin/starknet-devnet}"
[[ -x "$DEVNET" ]] || DEVNET="$(command -v starknet-devnet)" || { echo "devnet-loop.sh: starknet-devnet not found" >&2; exit 1; }
[[ -d "$ROOT/scripts/signer/node_modules/starknet" ]] || { echo "devnet-loop.sh: run npm ci in scripts/signer first" >&2; exit 1; }
command -v bun >/dev/null || { echo "devnet-loop.sh: bun not found (it runs the loop: game-core is TypeScript)" >&2; exit 1; }
[[ -d "$ROOT/packages/game-core/node_modules/@scure/starknet" ]] ||
  { echo "devnet-loop.sh: run bun install --frozen-lockfile at the root first (game-core's packages)" >&2; exit 1; }
URL="http://127.0.0.1:$PORT"
if curl -s -o /dev/null "$URL/is_alive"; then echo "devnet-loop.sh: a node already answers on $URL: not a fresh one" >&2; exit 1; fi
WORK="$(mktemp -d)"
"$DEVNET" --host 127.0.0.1 --port "$PORT" --seed 42 >"$WORK/node.log" 2>&1 &
NODE=$!
trap 'kill "$NODE" 2>/dev/null || true; wait "$NODE" 2>/dev/null || true; rm -rf "$WORK"' EXIT
for _ in $(seq 1 60); do curl -s -o /dev/null "$URL/is_alive" && break; sleep 1; done
curl -s -o /dev/null "$URL/is_alive" || { echo "devnet-loop.sh: the node did not start" >&2; exit 1; }
echo "== a fresh starknet-devnet on $URL ($("$DEVNET" --version 2>/dev/null | head -1))"
# deploy.sh writes the unmerged file in a folder of its TMPDIR: this run's, removed at the end
TMPDIR="$WORK" RPC_URL="$URL" "$ROOT/scripts/deploy.sh" devnet --unmerged ${FLAGS[@]+"${FLAGS[@]}"} >"$WORK/deploy.log" 2>&1 ||
  { tail -30 "$WORK/deploy.log"; echo "devnet-loop.sh: the deployment failed" >&2; exit 1; }
# Its last lines name the file: '== unmerged deployment file (...)' with the economy, '== deployment file (...)' without
FILE="$(sed -n 's/^== \(unmerged \)\{0,1\}deployment file (\(.*\)):$/\2/p' "$WORK/deploy.log" | tail -1)"
[[ -n "$FILE" && -f "$FILE" ]] || { echo "devnet-loop.sh: no deployment file in deploy.sh's output" >&2; exit 1; }
grep -E '^== (smoke ok|wrote)' "$WORK/deploy.log" | sed 's/^/   deploy.sh: /'
bun "$ROOT/scripts/signer/devnet-loop.mjs" --deployment "$FILE" --rpc "$URL"
