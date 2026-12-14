// swift-tools-version:6.0
import PackageDescription

// Research tool for the color-mode work (RGB/YCbCr link selection on Apple Silicon).
// Build: DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release
// Kept apart from the app target on purpose: it calls private APIs that change the link.
let package = Package(
    name: "cinemac-probe",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "cinemac-probe",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("AppKit"),
                .linkedFramework("ColorSync"),
            ]
        ),
        .testTarget(name: "cinemac-probe-tests", dependencies: ["cinemac-probe"]),
    ],
    swiftLanguageModes: [.v5]
)
