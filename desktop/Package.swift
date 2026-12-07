// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "KOWRKDesktop",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "KOWRKDesktop", targets: ["KOWRKDesktop"]),
        .executable(name: "KOWRKUpdateAgent", targets: ["KOWRKUpdateAgent"])
    ],
    dependencies: [
        .package(url: "https://github.com/livekit/client-sdk-swift.git", exact: "2.19.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.10.1")
    ],
    targets: [
        .systemLibrary(name: "KowrkCore"),
        .executableTarget(
            name: "KOWRKUpdateAgent",
            dependencies: [.product(name: "Sparkle", package: "Sparkle")],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../../../../Frameworks"])
            ]
        ),
        .executableTarget(
            name: "KOWRKDesktop",
            dependencies: [
                "KowrkCore",
                .product(name: "LiveKit", package: "client-sdk-swift"),
                .product(name: "Sparkle", package: "Sparkle")
            ],
            linkerSettings: [
                .unsafeFlags(["-L", Context.packageDirectory + "/../native/target/swift-core/release"]),
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Security"),
                .linkedLibrary("iconv")
            ]
        )
    ],
    swiftLanguageModes: [.v5]
)
