// swift-tools-version:5.9
// The protocol crate for Swift (#1222): the bindings UniFFI generates from services/crates/protocol-swift
// (scripts/services/swift-bindings.sh), over the crate's static library. No application: it exists so that the crate stays
// usable from Swift. Built and tested on macOS by .github/workflows/swift.yaml:
//
//   cargo build -p paved-protocol-swift --locked     (in services/)
//   swift test --package-path services/swift -Xlinker -L"$PWD/services/target/debug"
import PackageDescription

let package = Package(
    name: "PavedProtocol",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .library(name: "PavedProtocol", targets: ["PavedProtocol"]),
    ],
    targets: [
        // The generated C header and the module map that links libpaved_protocol_swift.a.
        .systemLibrary(name: "PavedProtocolFFI", path: "Sources/PavedProtocolFFI"),
        .target(name: "PavedProtocol", dependencies: ["PavedProtocolFFI"], path: "Sources/PavedProtocol"),
        .testTarget(name: "PavedProtocolTests", dependencies: ["PavedProtocol"], path: "Tests/PavedProtocolTests"),
    ]
)
