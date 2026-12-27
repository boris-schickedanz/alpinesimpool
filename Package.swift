// swift-tools-version: 6.2
// Zero third-party packages. Language mode v5 keeps the Linux toolchain and
// the macOS app on one set of sources. The SwiftUI app target is omitted on
// Linux; .macOS(.v26) is the deployment target when this manifest is evaluated
// on macOS. If an older SwiftPM has no .v26, change that one case to .v15.

import PackageDescription

var products: [Product] = [
    .library(name: "AlpineSimPoolCore", targets: ["AlpineSimPoolCore"]),
    .executable(name: "alpinesimpool", targets: ["alpinesimpool"]),
]

var targets: [Target] = [
    .target(name: "AlpineSimPoolCore"),
    .executableTarget(name: "alpinesimpool", dependencies: ["AlpineSimPoolCore"]),
    .testTarget(name: "AlpineSimPoolCoreTests", dependencies: ["AlpineSimPoolCore"]),
]

#if os(macOS)
products.append(.executable(name: "AlpineSimPoolApp", targets: ["AlpineSimPoolApp"]))
targets.append(
    .executableTarget(
        name: "AlpineSimPoolApp",
        dependencies: ["AlpineSimPoolCore"],
        path: "App",
        resources: [.copy("Fonts"), .copy("Images")]
    )
)
#endif

let package = Package(
    name: "AlpineSimPool",
    platforms: [
        .macOS(.v26),
    ],
    products: products,
    targets: targets,
    swiftLanguageModes: [.v5]
)
