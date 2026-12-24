// swift-tools-version: 6.2
import PackageDescription

// As the app target is built.
let settings: [SwiftSetting] = [
    .defaultIsolation(MainActor.self),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
]

let package = Package(
    name: "KoroLibrary",
    platforms: [.iOS("27.0"), .macOS("27.0")],
    products: [
        .library(name: "KoroLibrary", targets: ["KoroLibrary"])
    ],
    dependencies: [
        .package(path: "../BookImport"),
        // The version the app pins (see Koro.xcodeproj Package.resolved).
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", exact: "0.9.20"),
    ],
    targets: [
        .target(
            name: "KoroLibrary",
            dependencies: ["BookImport", .product(name: "ZIPFoundation", package: "ZIPFoundation")],
            swiftSettings: settings
        ),
        // `Shared` is compiled into the app's tests too.
        .testTarget(
            name: "KoroLibraryTests",
            dependencies: ["KoroLibrary", "BookImport", .product(name: "ZIPFoundation", package: "ZIPFoundation")],
            swiftSettings: settings
        ),
    ]
)
