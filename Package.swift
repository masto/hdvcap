// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "hdvcap",
    platforms: [.macOS(.v13)],
    targets: [
        .target(
            name: "CAVC",
            path: "Sources/CAVC",
            exclude: ["LICENSE-tapecap", "avs/NOTICE.md"],
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("avs"),
                .headerSearchPath("."),
                // Apple's decades-old sample code: silence the expected noise.
                .unsafeFlags([
                    "-Wno-deprecated-declarations", "-Wno-invalid-source-encoding",
                    "-Wno-writable-strings", "-Wno-format-security",
                    "-Wno-unused-variable", "-Wno-unused-private-field", "-Wno-unused-function",
                ]),
            ],
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreServices"),
            ]
        ),
        .executableTarget(
            name: "hdvcap",
            dependencies: ["CAVC"],
            path: "Sources/hdvcap"
        ),
    ],
    cxxLanguageStandard: .cxx14
)
