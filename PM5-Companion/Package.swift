// swift-tools-version: 5.9
import PackageDescription

#if os(macOS)
let wireTarget: Target = .target(name: "PM5Wire", path: "Proxmark5/Sources", exclude: ["Views"])
let appTests: [Target] = [.testTarget(name: "PM5AppTests", dependencies: ["PM5Wire"], path: "Tests/PM5AppTests")]
#else
let wireTarget: Target = .target(name: "PM5Wire", path: "Proxmark5/Sources/Core")
let appTests: [Target] = []
#endif

let package = Package(
    name: "PM5Wire",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "PM5Wire", targets: ["PM5Wire"])],
    targets: [
        wireTarget,
        .testTarget(name: "PM5CoreTests", dependencies: ["PM5Wire"], path: "Tests/PM5CoreTests")
    ] + appTests
)
