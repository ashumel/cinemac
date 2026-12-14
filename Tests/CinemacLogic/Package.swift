// swift-tools-version:6.0
import PackageDescription

// Unit tests for Cinemac's pure display logic (Cinemac/ColorMode/Logic), which has no
// dependencies on the app. Sources/CinemacLogic is a symlink to that folder, so the app and the
// tests compile the very same files.
// Run: DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
let package = Package(
    name: "CinemacLogic",
    platforms: [.macOS("26.0")],
    targets: [
        .target(name: "CinemacLogic"),
        .testTarget(name: "CinemacLogicTests", dependencies: ["CinemacLogic"]),
    ]
)
