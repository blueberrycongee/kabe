// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Kabe",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "KabeCore", targets: ["KabeCore"]),
        .library(name: "KabeAssets", targets: ["KabeAssets"]),
        .library(name: "KabeShader", targets: ["KabeShader"]),
        .library(name: "KabeScript", targets: ["KabeScript"]),
        .library(name: "KabeAudio", targets: ["KabeAudio"]),
        .library(name: "KabeVideo", targets: ["KabeVideo"]),
        .library(name: "KabeScene", targets: ["KabeScene"]),
        .library(name: "KabeWeb", targets: ["KabeWeb"]),
        .library(name: "KabeDesktop", targets: ["KabeDesktop"]),
        .executable(name: "kabe-cli", targets: ["kabe-cli"]),
        .executable(name: "KabeApp", targets: ["KabeApp"]),
    ],
    targets: [
        .target(
            name: "KabeCore",
            dependencies: []
        ),
        .target(
            name: "KabeAssets",
            dependencies: ["KabeCore"]
        ),
        .target(
            name: "KabeShader",
            dependencies: ["KabeCore"]
        ),
        .target(
            name: "KabeScript",
            dependencies: ["KabeCore"]
        ),
        .target(
            name: "KabeAudio",
            dependencies: ["KabeCore"]
        ),
        .target(
            name: "KabeVideo",
            dependencies: ["KabeCore"]
        ),
        .target(
            name: "KabeScene",
            dependencies: [
                "KabeCore",
                "KabeAssets",
                "KabeShader",
                "KabeScript",
                "KabeAudio",
                "KabeVideo",
            ]
        ),
        .target(
            name: "KabeWeb",
            dependencies: ["KabeCore", "KabeAudio"]
        ),
        .target(
            name: "KabeDesktop",
            dependencies: [
                "KabeCore",
                "KabeScene",
                "KabeVideo",
                "KabeWeb",
                "KabeAudio",
            ]
        ),
        .executableTarget(
            name: "kabe-cli",
            dependencies: [
                "KabeCore",
                "KabeAssets",
                "KabeShader",
                "KabeScript",
                "KabeAudio",
                "KabeVideo",
                "KabeScene",
                "KabeWeb",
                "KabeDesktop",
            ]
        ),
        .executableTarget(
            name: "KabeApp",
            dependencies: [
                "KabeCore",
                "KabeAssets",
                "KabeShader",
                "KabeScript",
                "KabeAudio",
                "KabeVideo",
                "KabeScene",
                "KabeWeb",
                "KabeDesktop",
            ]
        ),
        // Tests
        .testTarget(name: "KabeCoreTests", dependencies: ["KabeCore"]),
        .testTarget(name: "KabeAssetsTests", dependencies: ["KabeAssets", "KabeCore"]),
        .testTarget(name: "KabeShaderTests", dependencies: ["KabeShader", "KabeCore"]),
        .testTarget(name: "KabeScriptTests", dependencies: ["KabeScript", "KabeCore"]),
        .testTarget(name: "KabeAudioTests", dependencies: ["KabeAudio", "KabeCore"]),
        .testTarget(name: "KabeVideoTests", dependencies: ["KabeVideo", "KabeCore"]),
        .testTarget(name: "KabeSceneTests", dependencies: ["KabeScene", "KabeCore", "KabeAssets", "KabeShader", "KabeScript"]),
        .testTarget(name: "KabeWebTests", dependencies: ["KabeWeb", "KabeCore"]),
        .testTarget(name: "KabeDesktopTests", dependencies: ["KabeDesktop", "KabeCore"]),
    ]
)
