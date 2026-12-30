// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SkydiveLite",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "SkydiveLite", targets: ["SkydiveLite"])],
    targets: [.executableTarget(name: "SkydiveLite", resources: [.process("Resources")])]
)
