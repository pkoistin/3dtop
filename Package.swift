// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "3dtop",
    platforms: [.macOS(.v12)],
    products: [
        .executable(name: "3dtop", targets: ["Top3D"])
    ],
    targets: [
        .executableTarget(
            name: "Top3D",
            path: "Sources/Top3D"
        )
    ]
)
