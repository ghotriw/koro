// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "BookImport",
    platforms: [.iOS("18.2"), .macOS(.v15)],
    products: [
        .library(name: "BookImport", targets: ["BookImport"])
    ],
    targets: [
        .target(name: "BookImport"),
        .testTarget(name: "BookImportTests", dependencies: ["BookImport"]),
    ]
)
