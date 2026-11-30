// swift-tools-version:6.4
import PackageDescription
import Foundation

/// The parts of Carbon the host has nothing to forward to, from Graphite
/// (https://github.com/PureSwift/Graphite), as C functions the thunks in
/// core/appkit call. CMake builds it with `swift build` and links the static
/// library into the Mac shell.
///
/// B32_GRAPHITE_PATH builds against a local Graphite checkout instead of the
/// pinned revision.
let graphite: Package.Dependency = if let path = ProcessInfo.processInfo.environment["B32_GRAPHITE_PATH"], !path.isEmpty {
    .package(name: "Graphite", path: path)
} else {
    .package(url: "https://github.com/PureSwift/Graphite.git", revision: "de22e12bcc78b507d4abb8cad38b54230cb612a6")
}

let package = Package(
    name: "B32Graphite",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "B32Graphite", type: .static, targets: ["B32Graphite"])
    ],
    dependencies: [graphite],
    targets: [
        .target(
            name: "B32Graphite",
            dependencies: [
                .product(name: "GraphiteCore", package: "Graphite"),
                .product(name: "Graphite2D", package: "Graphite"),
            ]
        )
    ]
)
