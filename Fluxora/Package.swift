// swift-tools-version: 6.0
//
// Fluxora — native macOS download manager.
// See Docs/ARCHITECTURE.md for module layout.
//
// Toolchain note: tools version 6.0 is the lowest that enables
// Swift 6 language mode (strict concurrency), which the project
// requires. The macOS 14 deployment target is owner-approved.

import PackageDescription

let package = Package(
    name: "Fluxora",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "FluxoraCore", targets: ["FluxoraCore"]),
        .executable(name: "FluxoraCLI", targets: ["FluxoraCLI"]),
        .executable(name: "FluxoraApp", targets: ["FluxoraApp"]),
        .executable(name: "FluxoraHTTPFixture", targets: ["FluxoraHTTPFixture"]),
    ],
    targets: [
        .target(name: "FluxoraCore"),
        .executableTarget(
            name: "FluxoraCLI",
            dependencies: ["FluxoraCore", "FluxoraEngine", "FluxoraStore", "FluxoraMedia", "FluxoraTorrent", "FluxoraDiscover"]
        ),

        // Phase 7 native SwiftUI app (personal use, no Xcode
        // project): plain SwiftPM executable bundled into
        // Fluxora.app by Scripts/build-app.sh. Imports the same
        // engine/queue/store as the CLI. See Docs/APP.md.
        .executableTarget(
            name: "FluxoraApp",
            dependencies: ["FluxoraCore", "FluxoraEngine", "FluxoraStore", "FluxoraMedia", "FluxoraTorrent", "FluxoraOrganize", "FluxoraDiscover", "FluxoraBridge"]
        ),

        // Phase 24 (reviving Phase 10) URL-scheme bridge:
        // pure fluxora:// parser, tiny library so it is
        // unit-testable (app target is not). No
        // dependencies. See Docs/EXTENSION.md.
        .target(
            name: "FluxoraBridge",
            path: "Sources/FluxoraBridge"
        ),

        // Phase 9 media engine: yt-dlp/ffmpeg discovery,
        // argument building, progress parsing, process runner.
        // External tools are NOT bundled (Homebrew-installed,
        // personal use); see Docs/MEDIA.md. No dependencies.
        .target(
            name: "FluxoraMedia",
            path: "Sources/FluxoraMedia"
        ),

        // Phase 11 torrent engine: aria2c discovery, magnet
        // parsing, argument building, progress parsing,
        // process runner. aria2 is NOT bundled
        // (Homebrew-installed, personal use); see
        // Docs/TORRENTS.md. No dependencies.
        .target(
            name: "FluxoraTorrent",
            path: "Sources/FluxoraTorrent"
        ),

        // Phase 12 advanced features: categories, speed
        // limits, history CSV. Pure helpers, no dependencies.
        .target(
            name: "FluxoraOrganize",
            path: "Sources/FluxoraOrganize"
        ),

        // Phase 13 authorized content discovery: Internet
        // Archive + Project Gutenberg search/parsers. Pure
        // helpers + URLSession client, no dependencies.
        // See Docs/DISCOVERY.md.
        .target(
            name: "FluxoraDiscover",
            path: "Sources/FluxoraDiscover"
        ),

        // Phase 3 sequential download engine; Phase 4 segmented;
        // Phase 5 resumable (depends on FluxoraStore for
        // persistence). Production code; system frameworks only.
        .target(
            name: "FluxoraEngine",
            dependencies: ["FluxoraCore", "FluxoraStore"],
            path: "Sources/FluxoraEngine"
        ),

        // Phase 5 persistence: SQLite-backed download records.
        // Depends only on FluxoraCore (record types are store-local;
        // see Docs/PERSISTENCE.md for the state mapping). Links the
        // system SQLite3 library shipped with macOS — still zero
        // external package dependencies.
        .target(
            name: "FluxoraStore",
            dependencies: ["FluxoraCore"],
            path: "Sources/FluxoraStore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),

        // Phase 2 test infrastructure. The fixture server lives in a
        // library target so tests can import it; the executable is a
        // thin development CLI wrapper around the same code.
        // Loopback-only; never imported by production targets and
        // never bundled into release applications.
        .target(
            name: "FluxoraHTTPFixtureSupport",
            path: "Sources/FluxoraHTTPFixtureSupport"
        ),
        .executableTarget(
            name: "FluxoraHTTPFixture",
            dependencies: ["FluxoraHTTPFixtureSupport"]
        ),
        .testTarget(name: "FluxoraCoreTests", dependencies: ["FluxoraCore"]),
        .testTarget(
            name: "FluxoraHTTPFixtureTests",
            dependencies: ["FluxoraHTTPFixtureSupport", "FluxoraCore"]
        ),
        .testTarget(
            name: "FluxoraEngineTests",
            dependencies: ["FluxoraEngine", "FluxoraStore", "FluxoraCore", "FluxoraHTTPFixtureSupport"]
        ),
        .testTarget(
            name: "FluxoraStoreTests",
            dependencies: ["FluxoraStore", "FluxoraCore"]
        ),
        .testTarget(
            name: "FluxoraMediaTests",
            dependencies: ["FluxoraMedia"]
        ),
        .testTarget(
            name: "FluxoraTorrentTests",
            dependencies: ["FluxoraTorrent"]
        ),
        .testTarget(
            name: "FluxoraOrganizeTests",
            dependencies: ["FluxoraOrganize"]
        ),
        .testTarget(
            name: "FluxoraDiscoverTests",
            dependencies: ["FluxoraDiscover"]
        ),
        .testTarget(
            name: "FluxoraBridgeTests",
            dependencies: ["FluxoraBridge"]
        ),
    ]
)
