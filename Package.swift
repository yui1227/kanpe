// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Kanpe",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "Kanpe",
            path: "Sources/Kanpe"
        ),
        .testTarget(
            name: "KanpeTests",
            dependencies: ["Kanpe"],
            path: "Tests/KanpeTests"
        ),
    ],
    swiftLanguageModes: [.v5]
)
