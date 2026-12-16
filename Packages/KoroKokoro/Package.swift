// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "KoroKokoro",
    platforms: [.macOS("27.0"), .iOS("27.0")],
    products: [.library(name: "KoroKokoro", targets: ["KoroKokoro"])],
    targets: [
        .target(name: "KokoroPipeline"),
        .target(name: "KoroKokoro", dependencies: ["KokoroPipeline"],
                resources: [.copy("Models"), .copy("hnsf_weights.json")]),
        .testTarget(name: "KoroKokoroTests", dependencies: ["KoroKokoro", "KokoroPipeline"])
    ]
)
