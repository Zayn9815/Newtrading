// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "QXCrashSignal",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "QXCrashSignal",
            targets: ["QXCrashSignal"]
        )
    ],
    targets: [
        .target(
            name: "QXCrashSignal",
            publicHeadersPath: "include"
        )
    ]
)
