// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "LibDiveComputer",
    platforms: [
        .iOS(.v15),
        .macOS(.v12),
    ],
    products: [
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
            dependencies: ["Clibdivecomputer"]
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
