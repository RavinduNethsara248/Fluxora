# Changelog

All notable changes to Fluxora will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Nothing yet.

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
