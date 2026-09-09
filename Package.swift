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
            path: "libdivecomputer",
            exclude: [
                "contrib",
                "doc",
                "examples",
                "m4",
                "src/Makefile.am",
                "src/libdivecomputer.symbols",
                "src/serial_win32.c",
                "src/usb.c",
                "src/usbhid.c",
                "Makefile.am",
                "configure.ac",
                "libdivecomputer.pc.in",
                "NEWS",
                "README",
            ],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("include"),
                .headerSearchPath("include/libdivecomputer"),
                .headerSearchPath("src"),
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
