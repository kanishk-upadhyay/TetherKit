// swift-tools-version: 5.10
import Foundation
import PackageDescription

let env = ProcessInfo.processInfo.environment
let tetherKitRoot: String = {
    if let override = env["TETHERKIT_ROOT"], !override.isEmpty {
        return override
    }
    let parent = URL(fileURLWithPath: Context.packageDirectory).deletingLastPathComponent()
    let nestedHeader = parent.appendingPathComponent("include/tetherkit/capi/tetherkit_c.h").path
    if FileManager.default.fileExists(atPath: nestedHeader) {
        return parent.path
    }
    return parent.appendingPathComponent("TetherKit").path
}()

let tetherKitIncludeDir = "\(tetherKitRoot)/include"
let tetherKitLibDir = "\(tetherKitRoot)/build/lib"

let package = Package(
    name: "TetherKitBar",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "tetherkit-daemon", targets: ["TetherKitDaemon"]),
        .executable(name: "TetherKitBar", targets: ["TetherKitBar"]),
    ],
    targets: [
        .target(
            name: "CTetherKit",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-I\(tetherKitIncludeDir)"])
            ]
        ),
        .target(
            name: "TetherKitShared"
        ),
        .executableTarget(
            name: "TetherKitDaemon",
            dependencies: ["TetherKitShared", "CTetherKit"],
            swiftSettings: [
                .unsafeFlags([
                    "-Xcc", "-I\(tetherKitIncludeDir)",
                ])
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-L\(tetherKitLibDir)",
                    "-Xlinker", "-rpath", "-Xlinker", tetherKitLibDir,
                ]),
                .linkedLibrary("tetherkit"),
                .linkedLibrary("System"),
                .linkedFramework("SystemConfiguration"),
            ]
        ),
        .executableTarget(
            name: "TetherKitBar",
            dependencies: ["TetherKitShared"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("IOKit"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("UserNotifications"),
            ]
        ),
        .testTarget(
            name: "TetherKitSharedTests",
            dependencies: ["TetherKitShared"]
        ),
    ]
)
