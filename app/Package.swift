// swift-tools-version:5.9
// S0ixStandby menu bar app. Built in GitHub CI by app/build.sh (macOS runner).
import PackageDescription

let package = Package(
    name: "S0ixStandbyApp",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "S0ixStandbyApp", path: "Sources/S0ixStandbyApp")
    ]
)
