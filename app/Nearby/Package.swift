// swift-tools-version:5.9
import PackageDescription

// Find phones nearby: the FIPS link over Apple peer-to-peer Wi-Fi (AWDL) and
// a hotspot / shared Wi-Fi, ported from Nostr Vault's NearbyLink (#3315,
// #3321). No dependency on the fipsnode lib: the tunnel hands it closures
// (NearbyNode), so `swift test` runs on a Mac with no Rust build.
let package = Package(
    name: "FipsNodeNearby",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "FipsNodeNearby", targets: ["FipsNodeNearby"])],
    targets: [
        .target(name: "FipsNodeNearby"),
        .testTarget(name: "FipsNodeNearbyTests", dependencies: ["FipsNodeNearby"]),
    ]
)
