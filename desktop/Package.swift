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
        // LiveKit 2.19.0 with the pending SDP offer rollback backported from #1265.
        .package(url: "https://github.com/ibotpafos/client-sdk-swift.git", revision: "1b72d7a7726658c370b09f9e401f726ecd16faa5"),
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
