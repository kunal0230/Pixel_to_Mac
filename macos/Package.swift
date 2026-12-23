// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Beamline",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "BeamlineCore", targets: ["BeamlineCore"]),
        .executable(name: "Beamline", targets: ["BeamlineApp"]),
        .executable(name: "beamline-selftest", targets: ["BeamlineSelfTest"]),
    ],
    targets: [
        .target(
            name: "BeamlineCore",
            linkerSettings: [
                .linkedLibrary("z"),
                .linkedFramework("Network"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("CoreWLAN"),
                .linkedFramework("Security"),
            ]
        ),
        .executableTarget(
            name: "BeamlineApp",
            dependencies: ["BeamlineCore"],
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
                .linkedFramework("CoreImage"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("UserNotifications"),
            ]
        ),
        .executableTarget(
            name: "BeamlineSelfTest",
            dependencies: ["BeamlineCore"]
        ),
    ]
)
