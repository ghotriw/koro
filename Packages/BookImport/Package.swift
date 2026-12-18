// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "BookImport",
    platforms: [.iOS("18.2"), .macOS(.v15)],
    products: [
        .library(name: "BookImport", targets: ["BookImport"])
    ],
    dependencies: [
        // The version the app pins (see Koro.xcodeproj Package.resolved).
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", exact: "0.9.20")
    ],
    targets: [
        .target(
            name: "BookImport",
            dependencies: [.product(name: "ZIPFoundation", package: "ZIPFoundation")]
        ),
        .testTarget(
            name: "BookImportTests",
            dependencies: ["BookImport", .product(name: "ZIPFoundation", package: "ZIPFoundation")]
        ),
    ]
)
