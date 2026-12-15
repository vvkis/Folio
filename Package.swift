// swift-tools-version: 5.10

import Foundation
import PackageDescription

// Some stand-alone Command Line Tools ship Testing macros in a nested folder.
let testingPlugins = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
let testFlags: [SwiftSetting] =
    FileManager.default.fileExists(atPath: testingPlugins)
    ? [.unsafeFlags(["-Xfrontend", "-plugin-path", "-Xfrontend", testingPlugins])] : []

let package = Package(
    name: "Folio",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Folio"),
        .testTarget(name: "FolioTests", dependencies: ["Folio"], swiftSettings: testFlags),
    ]
)
