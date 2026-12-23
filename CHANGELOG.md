# Changelog

All notable changes to Fluxora will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.16.2] - 2026-12-23

Audit-fix release: the bug findings from an external
code audit (BUG-01 to BUG-08 and RISK-03) were
adjudicated against the source, then fixed one PR at a
time with regression tests and green CI. Two design-first
risks (finalization recovery, multi-instance job history)
remain open for a later release.

### Fixed

- Queue resume no longer discards segmented progress; resumed downloads re-fetch only incomplete ranges (byte-range regression tests)
- Final flush failures are no longer swallowed in either download engine; durable bytes only are reported
- Queue database read failures surface as a storage error instead of being reported as idle
- UI Retry preserves the expected SHA-256 (and segment count); checksummed retries no longer divert to media/torrent sheets
- Custom `--db` no longer chmods a pre-existing shared directory; symlinked database directories are refused
- Pausing a non-resumable download warns first and leaves it paused instead of cancelling it
- Media height caps are now hard caps: the yt-dlp selector no longer falls back to an unrestricted format, so sources with nothing at or below the cap fail instead of exceeding it
- CLI distinguishes "database in use by another process" (exit 75) from filesystem locking errors (real error, exit 73); the app names storage problems instead of blaming another process
- Media and torrent stderr is line-buffered before parsing, so split ERROR lines and split UTF-8 are no longer lost

### Changed

- Licence declarations aligned to MIT everywhere (the nested licence file, nested README and in-app Settings/About text previously said GPL-3.0-or-later; copies of v1.16.1 already downloaded still show the old in-app text)
- Version unified to 1.16.2 across the app, CLI, bundle script (via the `VERSION` file), browser extension manifests and README
- README corrections: Gatekeeper/notarization disclosure, named release ZIP with checksum, tool search directories (PATH ignored by design), optional sevenzip, `swift run FluxoraApp`, roadmap and test counts (890)

## [1.16.1] - 2026-12-21

### Fixed

- CI workflow now runs `swift build` in the `Fluxora/` subfolder (`working-directory: Fluxora`), where Package.swift lives
- Simplified the insecure-batch alert text in ContentView.swift to avoid a Swift type-check timeout on CI
- README Swift badge and requirements corrected to Swift 6.0 and macOS 14 Sonoma
- README Architecture tree module names corrected to FluxoraCore, FluxoraEngine, FluxoraStore, FluxoraBridge, FluxoraCLI, FluxoraDiscover, FluxoraMedia, FluxoraOrganize, and FluxoraTorrent
- CONTRIBUTING.md clone path corrected to `cd Fluxora/Fluxora`

### Added

- README documentation of external dependencies: yt-dlp, ffmpeg, and aria2
- `swift test` step in the GitHub Actions build workflow
- Centered README header with CI status badge and anchor links, Architecture section
- Pull request template, SECURITY.md, and CODE_OF_CONDUCT.md

## [1.16.0] - 2026-12-21

### Added

- Full README with badges, features, installation, building-from-source, tech stack, roadmap, and license sections
- MIT LICENSE
- .gitignore for macOS, Swift Package Manager, and Xcode artifacts
- CONTRIBUTING.md and this CHANGELOG.md
- GitHub issue templates for bug reports and feature requests
- GitHub Actions build workflow running `swift build` on macos-latest
- Repository topics: macos, swift, swiftui, download-manager, native-app

### Notes

- Fluxora is a native macOS download manager built with SwiftUI.
