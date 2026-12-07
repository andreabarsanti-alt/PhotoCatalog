// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "PhotoCatalog",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "PhotoCatalog",
            path: "Sources/PhotoCatalog",
            linkerSettings: [.linkedFramework("WebKit"), .linkedFramework("AppKit"), .linkedFramework("Photos"),
                             .linkedFramework("AVFoundation"), .linkedLibrary("sqlite3")]
        )
    ]
)
