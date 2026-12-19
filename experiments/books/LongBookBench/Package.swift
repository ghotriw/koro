// swift-tools-version: 6.2
import PackageDescription

// Experiment, not app code: measures a long book (docs/books-library.md, Phase 3 step 6). It compiles the app's own
// sources from Koro/ (linked in Sources/LongBookBench/App) with the real BookImport package, so the models, the
// importer, the book screen's rules, the book text and the sync manifest are the ones the app runs.
// See ../MEASUREMENTS.md and run.py.
let package = Package(
    name: "LongBookBench",
    platforms: [.macOS("27.0")],
    dependencies: [
        .package(path: "../../../Packages/BookImport"),
        .package(path: "../../../Packages/KoroModels"),
        .package(path: "../../../Packages/SpeechAlignment"),
    ],
    targets: [
        .executableTarget(
            name: "LongBookBench",
            dependencies: [
                .product(name: "BookImport", package: "BookImport"),
                .product(name: "KoroModels", package: "KoroModels"),
                .product(name: "SpeechAlignmentCore", package: "SpeechAlignment"),
            ],
            swiftSettings: [
                .defaultIsolation(MainActor.self),
                .enableUpcomingFeature("MemberImportVisibility"),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                .enableUpcomingFeature("InferIsolatedConformances"),
            ]
        )
    ]
)
