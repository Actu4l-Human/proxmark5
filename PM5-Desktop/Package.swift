// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PM5Desktop",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "PM5Desktop", targets: ["PM5Desktop"])],
    targets: [
        // A link to PM5-Companion/Proxmark5/Sources/Core, so both apps speak to the PM5 with the same code.
        .target(name: "PM5Wire"),
        .target(name: "PM5DesktopCore", dependencies: ["PM5Wire"], resources: [.copy("Fixtures")]),
        .executableTarget(name: "PM5Desktop", dependencies: ["PM5DesktopCore", "PM5Wire"]),
        .testTarget(name: "PM5DesktopCoreTests", dependencies: ["PM5DesktopCore", "PM5Desktop", "PM5Wire"])
    ]
)
