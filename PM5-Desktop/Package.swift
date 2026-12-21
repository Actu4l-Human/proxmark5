// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PM5Desktop",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "PM5Desktop", targets: ["PM5Desktop"])],
    targets: [
        .target(name: "PM5DesktopCore", resources: [.copy("Fixtures")]),
        .executableTarget(name: "PM5Desktop", dependencies: ["PM5DesktopCore"]),
        .testTarget(name: "PM5DesktopCoreTests", dependencies: ["PM5DesktopCore"])
    ]
)
