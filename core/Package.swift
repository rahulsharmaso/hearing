// swift-tools-version:5.9
// HACore as a Swift package. The Mac app (mac/HearingAidMac.xcodeproj) uses it as a local package.
import PackageDescription

let package = Package(
    name: "HACore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "HACore", targets: ["HACore"])],
    targets: [
        .target(
            name: "HACore",
            path: "src",
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("."),
                .headerSearchPath("rnnoise"),
                .define("NDEBUG"),
            ]
        ),
    ],
    cLanguageStandard: .gnu11
)
