// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MacBluetoothProxy",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "MacBluetoothProxy",
            path: "Sources/MacBluetoothProxy"
        )
    ],
    swiftLanguageVersions: [.v5]
)
