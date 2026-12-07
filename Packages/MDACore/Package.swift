// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MDACore",
    platforms: [.macOS("15.0")],
    products: [.library(name: "MDACore", targets: ["MDACore"])],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        .target(name: "MDACore", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "MDACoreTests", dependencies: ["MDACore"]),
    ]
)
