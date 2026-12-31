// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "OpenDive",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "OpenDive", targets: ["OpenDive"])],
    targets: [.executableTarget(name: "OpenDive", resources: [.process("Resources")])]
)
