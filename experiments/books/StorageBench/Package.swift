// swift-tools-version: 6.2
import PackageDescription

// Experiment, not app code: compares three physical storages of chapter documents.
// See ../MEASUREMENTS.md and run.py.
let package = Package(
    name: "StorageBench",
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: "../../../Packages/BookImport")],
    targets: [
        .executableTarget(
            name: "StorageBench",
            dependencies: [.product(name: "BookImport", package: "BookImport")]
        )
    ]
)
