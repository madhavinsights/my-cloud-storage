// swift-tools-version:6.0
//
// SwiftPM manifest used to compile-check every target and run the CloudCore unit tests
// from the command line (`swift build`, `swift test`). The runnable, signed app + Finder
// extension is built from MyCloudStorage.xcodeproj, which compiles the same source folders.
//
// The SwiftUI app target needs the SwiftUI macro plugin that ships with full Xcode.
// With only the Command Line Tools, run `MCS_SKIP_APP=1 swift test` to leave it out.
import Foundation
import PackageDescription

let includeApp = ProcessInfo.processInfo.environment["MCS_SKIP_APP"] == nil

var targets: [Target] = [
    .target(
        name: "CloudCore",
        path: "Sources/CloudCore",
        linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    .target(
        name: "FileProviderExtension",
        dependencies: ["CloudCore"],
        path: "Sources/FileProviderExtension"
    ),
    .testTarget(
        name: "CloudCoreTests",
        dependencies: ["CloudCore"],
        path: "Tests/CloudCoreTests"
    ),
]
if includeApp {
    targets.append(.executableTarget(
        name: "MyCloudStorageApp",
        dependencies: ["CloudCore"],
        path: "Sources/MyCloudStorageApp"
    ))
}

let package = Package(
    name: "MyCloudStorage",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "CloudCore", targets: ["CloudCore"]),
    ],
    targets: targets,
    swiftLanguageModes: [.v5]
)
