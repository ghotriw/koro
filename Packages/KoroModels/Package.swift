// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "KoroModels",
    platforms: [.macOS("27.0"), .iOS("27.0")],
    products: [.library(name: "KoroModels", targets: ["KoroModels"])],
    targets: [
        .target(name: "KoroModels"),
        .testTarget(name: "KoroModelsTests", dependencies: ["KoroModels"])
    ]
)
