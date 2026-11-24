// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "AuMicReceiver", platforms: [.macOS(.v15)],
    products: [.executable(name: "AuMicReceiver", targets: ["AuMicReceiver"])],
    targets: [
        .target(name: "AuMicCore"),
        .executableTarget(name: "AuMicReceiver", dependencies: ["AuMicCore"]),
        .testTarget(name: "AuMicReceiverTests", dependencies: ["AuMicReceiver", "AuMicCore"]),
        .testTarget(name: "AuMicCoreTests", dependencies: ["AuMicCore"])
    ]
)
