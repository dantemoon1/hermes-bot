// swift-tools-version: 6.0
import PackageDescription

// What the Mac app and the iPhone app to come share beyond the gateway client: the models
// behind the screens (the roster, chats, groups, questions), with no views.
let package = Package(
    name: "HermesBotCore",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "HermesBotCore", targets: ["HermesBotCore"]),
        // For tests only, this package's and the Mac app's: runs `Tools/fake-gateway.py`.
        .library(name: "PretendGateway", targets: ["PretendGateway"]),
    ],
    dependencies: [
        .package(path: "../HermesKit"),
        .package(path: "../HermesBotUI"),
    ],
    targets: [
        .target(name: "HermesBotCore", dependencies: ["HermesKit", "HermesBotUI"]),
        .target(name: "PretendGateway"),
        .testTarget(name: "HermesBotCoreTests", dependencies: ["HermesBotCore", "HermesKit", "HermesBotUI", "PretendGateway"]),
    ]
)
