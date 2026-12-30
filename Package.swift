// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SwiftRTLSDR",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "SwiftRTLSDR",
            targets: ["SwiftRTLSDR"]
        ),
        .library(
            name: "CRTLSDR",
            targets: ["CRTLSDR"]
        ),
        .library(
            name: "SwiftRTLSDRCompat",
            type: .dynamic,
            targets: ["CRTLSDR"]
        ),
        .executable(
            name: "rtlsdr-probe",
            targets: ["rtlsdr-probe"]
        )
    ],
    targets: [
        .target(
            name: "CIOKitUSB",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation")
            ]
        ),
        .target(
            name: "SwiftRTLSDR",
            dependencies: ["CIOKitUSB"]
        ),
        .target(
            name: "CRTLSDRShim",
            dependencies: ["SwiftRTLSDR"]
        ),
        .target(
            name: "CRTLSDR",
            dependencies: ["CRTLSDRShim"],
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "rtlsdr-probe",
            dependencies: ["SwiftRTLSDR", "CRTLSDR"]
        ),
        .testTarget(
            name: "SwiftRTLSDRTests",
            dependencies: ["SwiftRTLSDR", "CRTLSDR", "CRTLSDRShim"]
        )
    ]
)
