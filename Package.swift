// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EquivalentPR",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "EquivalentPR", targets: ["EquivalentPR"])],
    targets: [.executableTarget(name: "EquivalentPR")]
)
