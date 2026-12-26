// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "swift-import",
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: "../../../koro-swift/Packages/BookImport")],
    targets: [.executableTarget(name: "swift-import", dependencies: ["BookImport"])]
)
