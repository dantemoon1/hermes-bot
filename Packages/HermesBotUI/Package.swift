// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HermesBotUI",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [.library(name: "HermesBotUI", targets: ["HermesBotUI"])],
    dependencies: [.package(path: "../HermesKit")],
    targets: [
        .target(name: "HermesBotUI", dependencies: ["HermesKit"]),
        .testTarget(name: "HermesBotUITests", dependencies: ["HermesBotUI"]),
    ]
)
