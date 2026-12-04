#!/bin/sh
# The protocol crate for the web (#1221, open point 2's alternative): services/crates/protocol-wasm built for
# wasm32-unknown-unknown (the `wasm` profile of services/Cargo.toml), then wasm-bindgen's web glue. The output is committed
# in packages/protocol/wasm/ with its hashes (wasm/SHA256SUMS): a client build compiles nothing.
#
#   sh packages/protocol/scripts/build-wasm.sh           rebuilds wasm/ and its SHA256SUMS
#   sh packages/protocol/scripts/build-wasm.sh --check   rebuilds into a temporary folder and fails on any byte that differs
#                                                         from the committed files (the CI's services job, bun run check)
#
# Needs cargo (rustup reads services/rust-toolchain.toml) and wasm-bindgen at the crate's version exactly: one on PATH at
# that version, else installed by cargo into services/target/tools/. The paths of the sources are written as /cargo/...
# and /services/..., so that the bytes are the same on every machine.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
services=$(cd "$here/../../services" && pwd)
BINDGEN=0.2.130

cargo_home=${CARGO_HOME:-$HOME/.cargo}
tab=$(printf '\037')
export CARGO_ENCODED_RUSTFLAGS="--remap-path-prefix=$cargo_home=/cargo$tab--remap-path-prefix=$services=/services"
(cd "$services" && cargo build -p paved-protocol-wasm --target wasm32-unknown-unknown --profile wasm --locked)

bindgen=$(command -v wasm-bindgen 2>/dev/null || true)
if [ -z "$bindgen" ] || [ "$("$bindgen" --version)" != "wasm-bindgen $BINDGEN" ]; then
  bindgen="$services/target/tools/bin/wasm-bindgen"
  [ -x "$bindgen" ] && [ "$("$bindgen" --version)" = "wasm-bindgen $BINDGEN" ] ||
    cargo install wasm-bindgen-cli --version "=$BINDGEN" --locked --root "$services/target/tools"
fi

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
"$bindgen" --target web --remove-name-section --remove-producers-section --out-dir "$out" --out-name protocol \
  "$services/target/wasm32-unknown-unknown/wasm/paved_protocol_wasm.wasm"
(cd "$out" && sha256sum protocol.d.ts protocol.js protocol_bg.wasm protocol_bg.wasm.d.ts > SHA256SUMS)

if [ "${1:-}" = "--check" ]; then
  if ! diff -r "$here/wasm" "$out" >/dev/null; then
    diff "$here/wasm/SHA256SUMS" "$out/SHA256SUMS" >&2 || true
    echo "packages/protocol/wasm/ does not match its source: run sh packages/protocol/scripts/build-wasm.sh" >&2
    exit 1
  fi
  echo "protocol wasm: matches its source ($(wc -c < "$out/protocol_bg.wasm") bytes)"
else
  rm -rf "$here/wasm"
  mkdir -p "$here/wasm"
  cp "$out"/* "$here/wasm/"
  echo "protocol wasm: built ($(wc -c < "$here/wasm/protocol_bg.wasm") bytes)"
fi
