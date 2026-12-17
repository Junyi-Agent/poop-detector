// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "PoopDetector",
    platforms: [.macOS("26.0")],
    targets: [
        .target(name: "PoopCore"),
        .executableTarget(name: "poopd", dependencies: ["PoopCore"]),
        .executableTarget(name: "poopctl", dependencies: ["PoopCore"]),
        .executableTarget(name: "PoopDetector", dependencies: ["PoopCore"]),
        .testTarget(name: "PoopCoreTests", dependencies: ["PoopCore"]),
    ],
    swiftLanguageModes: [.v5]
)
