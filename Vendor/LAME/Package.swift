// swift-tools-version:5.9
// LAME 4.0's MP3 encoder (libmp3lame), built as its own dynamic library so it
// stays a separate, replaceable LGPL component inside QuickGif.app.
import PackageDescription

let package = Package(
    name: "LAME",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "LAME", type: .dynamic, targets: ["LAME"]),
    ],
    targets: [
        .target(
            name: "LAME",
            path: "Sources/LAME",
            cSettings: [
                .define("HAVE_CONFIG_H"),
                .headerSearchPath("."),
                .headerSearchPath("libmp3lame"),
            ]
        ),
    ],
    cLanguageStandard: .gnu99
)
