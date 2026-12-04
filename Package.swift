// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "AudioWaveform",
    platforms: [
        .iOS(.v18),
        .macOS(.v15)
    ],
    products: [
        .library(name: "AudioWaveform", targets: ["AudioWaveform"]),
    ],
    targets: [
        .target(name: "AudioWaveform"),
        .testTarget(name: "AudioWaveformTests", dependencies: ["AudioWaveform"]),
    ]
)
