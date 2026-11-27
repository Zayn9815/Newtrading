// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "QXSignalEngine",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "QXSignalEngine",
            targets: ["QXSignalEngine"]
        )
    ],
    targets: [
        .target(
            name: "QXSignalEngine",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "QXSignalEngineTests",
            dependencies: ["QXSignalEngine"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ],
    swiftLanguageModes: [.v6]
)
