// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "KeepWorking",
    platforms: [
        .macOS(.v14)
    ],
    targets: [
        .executableTarget(name: "KeepWorking")
    ]
)
