// swift-tools-version:5.9
import PackageDescription

// FipsRadioLanes: radio lanes that carry a FIPS node's links to nearby phones
// (today: Bluetooth LE L2CAP, Myco/upstream FIPS wire). The radio runs in the
// APP, not the packet tunnel; each peer is handed to the node as a datagram
// relay on [::1] through the tunnel's bridge port (127.0.0.1:4240).
//
// Kept free of fips-apple app code so sits-ios can use it later. It knows no
// keys: only the node's PUBLIC mesh npub (from the bridge `hello`). Design:
// Option R in our BLE design notes (not public). `swift test` runs
// everything but the radio, on a Mac, with no Rust build.
let package = Package(
    name: "FipsRadioLanes",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "FipsRadioLanes", targets: ["FipsRadioLanes"])],
    targets: [
        .target(name: "FipsRadioLanes"),
        .testTarget(name: "FipsRadioLanesTests", dependencies: ["FipsRadioLanes"]),
    ]
)
