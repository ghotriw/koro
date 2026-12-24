// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ReaderTests",
    platforms: [.macOS("27.0")],
    dependencies: [
        .package(path: "../../Packages/BookImport"),
        .package(path: "../../Packages/KoroLibrary"),
    ],
    targets: [
        .testTarget(
            name: "ReaderTests",
            dependencies: [
                .product(name: "BookImport", package: "BookImport"),
                .product(name: "KoroLibrary", package: "KoroLibrary"),
            ],
            path: "Tests",
            swiftSettings: [
                .defaultIsolation(MainActor.self)
            ])
    ]
)
