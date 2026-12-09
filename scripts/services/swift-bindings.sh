#!/bin/sh
# The protocol crate's Swift bindings (#1222): services/crates/protocol-swift built as a static library, then UniFFI's
# generator (the crate's `uniffi-bindgen`, at the crate's UniFFI version) reads it and writes the Swift module and its C
# header. They are committed in the Swift package (services/swift/Sources); the macOS job (.github/workflows/swift.yaml)
# links the library and runs the package's test on the shared vectors.
#
#   sh scripts/services/swift-bindings.sh           rewrites the generated files
#   sh scripts/services/swift-bindings.sh --check   generates into a temporary folder and fails on any byte that differs
#                                                    from the committed files (the CI's services job, bun run check)
#
# Needs cargo (rustup reads services/rust-toolchain.toml). The generated files do not depend on the platform.
set -eu
mode=${1:-write}
root=$(cd "$(dirname "$0")/../.." && pwd)
services="$root/services"
sources="$services/swift/Sources"

(cd "$services" && cargo build -p paved-protocol-swift --locked)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
(cd "$services" && cargo run -q -p paved-protocol-swift --features cli --bin uniffi-bindgen --locked -- \
  generate --library target/debug/libpaved_protocol_swift.a --language swift --no-format --out-dir "$out")

# The module map is the package's own (services/swift/Sources/PavedProtocolFFI/module.modulemap: it links the library).
set -- "PavedProtocol/PavedProtocol.swift" "PavedProtocolFFI/PavedProtocolFFI.h"
mkdir -p "$out/PavedProtocol" "$out/PavedProtocolFFI"
mv "$out/PavedProtocol.swift" "$out/PavedProtocol/"
mv "$out/PavedProtocolFFI.h" "$out/PavedProtocolFFI/"

status=0
for file in "$@"; do
  if [ "$mode" = --check ]; then
    cmp -s "$sources/$file" "$out/$file" || { echo "services/swift/Sources/$file differs from its crate" >&2; status=1; }
  else
    cp "$out/$file" "$sources/$file"
  fi
done
[ $status = 0 ] || { echo "run sh scripts/services/swift-bindings.sh" >&2; exit 1; }
echo "protocol swift bindings: $( [ "$mode" = --check ] && echo "match their crate" || echo written)"
