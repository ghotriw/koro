// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ReaderTests",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(path: "../../Packages/BookImport")
    ],
    targets: [
        .testTarget(
            name: "ReaderTests",
            dependencies: [.product(name: "BookImport", package: "BookImport")],
            path: "Tests",
            swiftSettings: [
                .defaultIsolation(MainActor.self)
            ])
    ]
)
