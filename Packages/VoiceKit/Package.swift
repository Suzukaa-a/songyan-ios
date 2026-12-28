// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VoiceKit",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [.library(name: "VoiceKit", targets: ["VoiceKit"])],
    targets: [
        .target(
            name: "CSongyanVoice",
            cxxSettings: [
                .headerSearchPath("speech"), .headerSearchPath("editor"),
                .define("SONGYAN_QUANT_KERNELS_ONLY"),
                // RimeKit links its own copy of the shared linear algebra kernels.
                .define("songyan", to: "songyan_voice"),
                .unsafeFlags(["-O3", "-fvisibility=hidden", "-fvisibility-inlines-hidden"]),
            ]),
        .target(name: "VoiceKit", dependencies: ["CSongyanVoice"]),
        .testTarget(name: "VoiceKitTests", dependencies: ["VoiceKit"]),
    ],
    swiftLanguageModes: [.v6],
    cxxLanguageStandard: .cxx20
)
