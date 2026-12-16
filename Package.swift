// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "Ormma",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "OrmmaReadCore", targets: ["OrmmaReadCore"]),
        .library(name: "OrmmaCore", targets: ["OrmmaCore"]),
        .library(name: "OrmmaLLM", targets: ["OrmmaLLM"]),
        // The app product is not called "Ormma": on a case-insensitive disk it would collide with the `ormma` tool.
        .executable(name: "OrmmaApp", targets: ["OrmmaApp"]),
        .executable(name: "ormma", targets: ["OrmmaCLI"]),
        .executable(name: "ormma-mcp", targets: ["OrmmaMCP"]),
        .executable(name: "OrmmaParser", targets: ["OrmmaParser"]),
        .executable(name: "ormma-eval", targets: ["OrmmaEval"]),
        .executable(name: "ormma-stress", targets: ["OrmmaStress"])
    ],
    targets: [
        .target(
            name: "COrmmaObjCBridge",
            path: "Sources/COrmmaObjCBridge",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-fobjc-arc"])
            ]
        ),
        // Slim read/query/MCP core: ZERO AppKit, ZERO PDFKit, ZERO Vision, ZERO URLSession/CFNetwork (PRIV-02, PERF-15).
        .target(
            name: "OrmmaReadCore",
            dependencies: [],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedLibrary("compression"),
                .linkedFramework("NaturalLanguage"),
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreML")
            ]
        ),
        // Full indexing + parsers core (ZERO URLSession / CFNetwork so OrmmaParser.xpc links no network stack: PRIV-02).
        .target(
            name: "OrmmaCore",
            dependencies: ["OrmmaReadCore", "COrmmaObjCBridge"],
            linkerSettings: [
                .linkedFramework("PDFKit"),
                .linkedFramework("Vision"),
                .linkedFramework("CoreServices"),
                .linkedFramework("AppKit"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        // Loopback-only local LLM client (isolated from OrmmaCore so OrmmaParser.xpc never links CFNetwork).
        .target(
            name: "OrmmaLLM",
            dependencies: ["OrmmaReadCore"]
        ),
        .executableTarget(
            name: "OrmmaApp",
            dependencies: ["OrmmaCore", "OrmmaLLM"],
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("PDFKit"),
                .linkedFramework("QuickLookUI")
            ]
        ),
        // Command-line tool: index folders, search, ask, print MCP client config. Same index as the app.
        .executableTarget(
            name: "OrmmaCLI",
            dependencies: ["OrmmaCore", "OrmmaLLM"]
        ),
        // Slim MCP stdio server: depends ONLY on OrmmaReadCore (no AppKit/PDFKit/Vision/CFNetwork!).
        .executableTarget(
            name: "OrmmaMCP",
            dependencies: ["OrmmaReadCore"]
        ),
        // Sandboxed XPC parser helper executable (depends ONLY on OrmmaCore — zero CFNetwork linkage!).
        .executableTarget(
            name: "OrmmaParser",
            dependencies: ["OrmmaCore"]
        ),
        // Pure scoring logic for `ormma-eval devset` (Foundation only).
        .target(
            name: "OrmmaEvalKit",
            dependencies: []
        ),
        .executableTarget(
            name: "OrmmaEval",
            dependencies: ["OrmmaCore", "OrmmaLLM", "OrmmaEvalKit"]
        ),
        .executableTarget(
            name: "OrmmaStress",
            dependencies: ["OrmmaCore"]
        ),
        .testTarget(
            name: "OrmmaCoreTests",
            dependencies: ["OrmmaCore", "OrmmaLLM", "OrmmaEvalKit"]
        )
    ]
)
