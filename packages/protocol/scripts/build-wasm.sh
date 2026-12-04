#!/bin/sh
# The protocol crate for the web (#1221, open point 2's alternative): services/crates/protocol-wasm built for
# wasm32-unknown-unknown (the `wasm` profile of services/Cargo.toml), then wasm-bindgen's web glue. The output is committed
# in packages/protocol/wasm/ with its hashes (wasm/SHA256SUMS): a client build compiles nothing.
#
#   sh packages/protocol/scripts/build-wasm.sh           rebuilds wasm/ and its SHA256SUMS
#   sh packages/protocol/scripts/build-wasm.sh --check   rebuilds into a temporary folder and fails on any byte that differs
#                                                         from the committed files (the CI's services job, bun run check)
#
# Needs cargo (rustup reads services/rust-toolchain.toml) and, at the crate's version exactly, wasm-bindgen: one on PATH at
# that version, else its release archive at the checksums below, kept in services/target/tools/. The paths of the sources
# are written as /cargo/... and /services/..., so that the bytes are the same on every machine.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
services=$(cd "$here/../../services" && pwd)
BINDGEN=0.2.130

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) target=x86_64-unknown-linux-musl; sha=9687f3bb551b9f66f37ed32a40d7913a00f7962db653054e56857bc306c3227f ;;
  Linux-aarch64) target=aarch64-unknown-linux-gnu; sha=cc8dd8e90aa9111758168d30c63a14b7f0276997d9d60d3e160a1fb5e7d3b919 ;;
  Darwin-arm64) target=aarch64-apple-darwin; sha=b90ddb9357f584b1af897d58ad77e4cce2b48fc17e2a967bc249a87f72809444 ;;
  Darwin-x86_64) target=x86_64-apple-darwin; sha=eb209c115b7cb95832423c1aa3f4d06d6c53f63ef74fc4b6fb79ef0b2eea5f10 ;;
  *) echo "protocol wasm: no wasm-bindgen release for $(uname -s)-$(uname -m)" >&2; exit 1 ;;
esac

cargo_home=${CARGO_HOME:-$HOME/.cargo}
tab=$(printf '\037')
export CARGO_ENCODED_RUSTFLAGS="--remap-path-prefix=$cargo_home=/cargo$tab--remap-path-prefix=$services=/services"
(cd "$services" && cargo build -p paved-protocol-wasm --target wasm32-unknown-unknown --profile wasm --locked)

bindgen=$(command -v wasm-bindgen 2>/dev/null || true)
if [ -z "$bindgen" ] || [ "$("$bindgen" --version)" != "wasm-bindgen $BINDGEN" ]; then
  tools="$services/target/tools/wasm-bindgen-$BINDGEN"
  bindgen="$tools/wasm-bindgen"
  if [ ! -x "$bindgen" ]; then
    name="wasm-bindgen-$BINDGEN-$target"
    tmp=$(mktemp -d)
    curl -fsSL --proto '=https' --tlsv1.2 -o "$tmp/$name.tar.gz" \
      "https://github.com/wasm-bindgen/wasm-bindgen/releases/download/$BINDGEN/$name.tar.gz"
    (cd "$tmp" && echo "$sha  $name.tar.gz" | sha256sum -c - >/dev/null) || { echo "protocol wasm: checksum mismatch" >&2; exit 1; }
    tar -xzf "$tmp/$name.tar.gz" -C "$tmp"
    mkdir -p "$tools"
    cp "$tmp/$name/wasm-bindgen" "$bindgen"
    rm -rf "$tmp"
  fi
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
