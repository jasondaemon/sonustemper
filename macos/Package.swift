// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SonusTemper",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "SonusTemper", targets: ["SonusTemper"])],
    targets: [.executableTarget(name: "SonusTemper")]
)
