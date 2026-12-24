// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "KoroLibrary",
    platforms: [.iOS("27.0"), .macOS("27.0")],
    products: [
        .library(name: "KoroLibrary", targets: ["KoroLibrary"])
    ],
    dependencies: [
        .package(path: "../BookImport")
    ],
    targets: [
        .target(
            name: "KoroLibrary",
            dependencies: ["BookImport"],
            // As the app target is built.
            swiftSettings: [
                .defaultIsolation(MainActor.self),
                .enableUpcomingFeature("MemberImportVisibility"),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                .enableUpcomingFeature("InferIsolatedConformances"),
            ]
        )
    ]
)
