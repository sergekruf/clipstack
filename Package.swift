// swift-tools-version: 6.2
import PackageDescription

let strict: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
]

let package = Package(
    name: "ClipStack",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "ClipStack", targets: ["ClipStackApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.0"),
        .package(url: "https://github.com/sindresorhus/KeyboardShortcuts.git", exact: "1.10.0"),
    ],
    targets: [
        .target(
            name: "ClipCore",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")],
            swiftSettings: strict
        ),
        .target(
            name: "ClipSystem",
            dependencies: ["ClipCore"],
            swiftSettings: strict
        ),
        .executableTarget(
            name: "ClipStackApp",
            dependencies: [
                "ClipCore", "ClipSystem",
                .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts"),
            ],
            swiftSettings: strict
        ),
        .testTarget(name: "ClipCoreTests", dependencies: ["ClipCore", .product(name: "GRDB", package: "GRDB.swift")], swiftSettings: strict),
        .testTarget(name: "ClipSystemTests", dependencies: ["ClipSystem", "ClipCore"], swiftSettings: strict),
    ]
)
