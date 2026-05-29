// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "WifiSwitcher",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "wifi-switcher", targets: ["WifiSwitcher"])
    ],
    targets: [
        .executableTarget(
            name: "WifiSwitcher",
            linkerSettings: [
                .linkedFramework("CoreWLAN"),
                .linkedFramework("SystemConfiguration")
            ]
        )
    ]
)
