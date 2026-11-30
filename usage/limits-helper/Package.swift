// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ClaudeLimitsHelper",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "ClaudeLimitsRedeem", path: ".", exclude: ["main.swift", "Tests"], sources: ["Redeem.swift"]),
        .testTarget(name: "ClaudeLimitsRedeemTests", dependencies: ["ClaudeLimitsRedeem"], path: "Tests"),
    ])
