// swift-tools-version:6.4
import PackageDescription

let package = Package(
    name: "AutomationExperiment",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(name: "swift-model", path: "../.."),
        .package(url: "https://github.com/pointfreeco/swift-dependencies", from: "1.13.0"),
    ],
    targets: [
        .executableTarget(name: "AutomationExperiment", dependencies: [
            .product(name: "SwiftModel", package: "swift-model"),
            .product(name: "Dependencies", package: "swift-dependencies"),
        ]),
    ]
)
