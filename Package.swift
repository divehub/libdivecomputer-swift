// swift-tools-version:5.10
import PackageDescription
import Foundation

let cliInfoPlist = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("Sources/ShearwaterCLI/Info.plist").path

let package = Package(
    name: "LibDiveComputer",
    platforms: [
        .iOS(.v15),
        .macOS(.v12),
    ],
    products: [
        .executable(name: "shearwater-cli", targets: ["ShearwaterCLI"]),
        .library(
            name: "Clibdivecomputer",
            targets: ["Clibdivecomputer"]
        ),
        .library(
            name: "LibDiveComputer",
            targets: ["LibDiveComputer"]
        ),
        .executable(
            name: "dctool",
            targets: ["dctool"]
        ),
    ],
    targets: [
        .executableTarget(
            name: "ShearwaterCLI",
            dependencies: ["LibDiveComputer"],
            exclude: ["Info.plist"],
            linkerSettings: [.unsafeFlags([
                "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", cliInfoPlist,
            ], .when(platforms: [.macOS]))]
        ),
        .testTarget(name: "ShearwaterCLITests", dependencies: ["ShearwaterCLI"]),
        .target(
            name: "Clibdivecomputer",
            // Keep upstream sources and wrapper-owned generated headers separate.
            path: ".",
            exclude: [
                "libdivecomputer/src/Makefile.am",
                "libdivecomputer/src/libdivecomputer.symbols",
                "libdivecomputer/src/libdivecomputer.rc",
                "libdivecomputer/src/serial_win32.c",
                "libdivecomputer/src/usb.c",
                "libdivecomputer/src/usbhid.c",
            ],
            sources: ["libdivecomputer/src"],
            publicHeadersPath: "Sources/Clibdivecomputer/include",
            cSettings: [
                .headerSearchPath("Sources/Clibdivecomputer/include"),
                .headerSearchPath("libdivecomputer/include"),
                .headerSearchPath("libdivecomputer/include/libdivecomputer"),
                .headerSearchPath("libdivecomputer/src"),
                .define("HAVE_PTHREAD_H"),
            ]
        ),
        .target(
            name: "LibDiveComputer",
            dependencies: ["Clibdivecomputer"],
            resources: [.copy("Resources/teric.bin")]
        ),
        .executableTarget(
            name: "dctool",
            dependencies: ["Clibdivecomputer"]
        ),
        .testTarget(
            name: "ClibdivecomputerTests",
            dependencies: ["Clibdivecomputer"]
        ),
        .testTarget(
            name: "LibDiveComputerTests",
            dependencies: ["LibDiveComputer"]
        ),
    ]
)
