// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "VolumeGuard",
    platforms: [
        .macOS("14.2")
    ],
    products: [
        .executable(name: "VolumeGuard", targets: ["VolumeGuard"])
    ],
    targets: [
        .target(
            name: "VLAtomics",
            path: "Sources/VLAtomics",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "VolumeGuard",
            dependencies: ["VLAtomics"],
            path: "Sources/VolumeGuard"
        )
    ]
)