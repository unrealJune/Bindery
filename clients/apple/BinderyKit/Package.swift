// swift-tools-version: 6.2
import PackageDescription

// Everything about Bindery that is not a screen: the client API, EPUB reading, the sync
// loop, and what is kept on the device. No UIKit, no AppKit, no SwiftUI — so it is tested
// with `swift test` on a Mac, without a simulator.
let package = Package(
    name: "BinderyKit",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [.library(name: "BinderyKit", targets: ["BinderyKit"])],
    targets: [
        .target(name: "BinderyKit"),
        .testTarget(name: "BinderyKitTests", dependencies: ["BinderyKit"]),
    ]
)
