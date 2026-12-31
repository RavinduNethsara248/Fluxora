<div align="center">

# Fluxora

**A native macOS download manager built with SwiftUI**

Fast, clean, and familiar downloads — no Electron, no account, no compromises.

[![Build](https://github.com/RavinduNethsara248/Fluxora/actions/workflows/build.yml/badge.svg)](https://github.com/RavinduNethsara248/Fluxora/actions/workflows/build.yml) ![Platform](https://img.shields.io/badge/platform-macOS-blue) ![Swift](https://img.shields.io/badge/Swift-6.0-orange) ![SwiftUI](https://img.shields.io/badge/UI-SwiftUI-blue) ![License](https://img.shields.io/badge/license-MIT-green) ![Release](https://img.shields.io/github/v/release/RavinduNethsara248/Fluxora)

[Features](#features) · [Installation](#installation) · [Building from Source](#building-from-source) · [Tech Stack](#tech-stack) · [Architecture](#architecture) · [Roadmap](#roadmap) · [Contributing](#contributing) · [License](#license)

</div>

---

**Fluxora** is a native macOS download manager built with SwiftUI. It provides a fast, clean, and familiar Mac experience for downloading files, tracking progress, and organizing completed downloads.

![Fluxora main window](docs/screenshots/main-window.jpg)

See the [keyboard shortcuts reference](docs/keyboard-shortcuts.md) for menu, sidebar filter, and sheet shortcuts.

## Features

- Native SwiftUI interface designed for macOS
- Add downloads by URL and monitor live progress
- Pause, resume, and cancel downloads
- Download queue with concurrent download management
- Speed, file size, and remaining-time indicators
- Organized download history and completed-downloads view
- Reveal downloaded files in Finder
- Media downloads via yt-dlp/ffmpeg and torrents via aria2 (seeding off by default)
- Browser extension (Chrome/Firefox), clipboard link detection, menu-bar mini mode
- Scheduled downloads, bandwidth limiting, categories, SHA-256 verification
- Lightweight, fast, and privacy-respecting - no account required

## Installation

1. Go to the [Releases](https://github.com/RavinduNethsara248/Fluxora/releases) page.
2. Download `Fluxora-v1.16.2.zip` (not the source-code archive) and verify its SHA-256 against the checksum in the release notes.
3. Unzip it and move **Fluxora.app** to your **Applications** folder.
4. Launch Fluxora from Applications or Spotlight.

> **Gatekeeper:** Fluxora is ad-hoc signed with the hardened runtime; it is **not notarized** and has no Developer ID. On first launch macOS will warn that the developer cannot be verified. If you downloaded it from this repository and the checksum matches, approve it via **System Settings → Privacy & Security → Open Anyway** (or right-click → **Open** on older macOS). Do not disable Gatekeeper. Building from source (below) avoids the warning entirely.

> Requirements: macOS 14 Sonoma or later, Swift 6.0 toolchain for building from source.

### External Dependencies

Some Fluxora features rely on external command-line tools that are **not bundled** with the app. Install them separately (for example with [Homebrew](https://brew.sh)):

- **yt-dlp** - media/site extraction for supported video and audio downloads
- **ffmpeg** - media conversion and merging downloaded streams
- **aria2** (`aria2c`) - accelerated and torrent downloads
- **sevenzip** (`7z`, optional, 25.00 or newer) - `.7z`/`.rar` archive extraction only

```bash
brew install yt-dlp ffmpeg aria2
brew install sevenzip   # optional
```

Core HTTP downloads work without these tools. Fluxora looks for yt-dlp/ffmpeg/aria2c only in `/opt/homebrew/bin`, `/usr/local/bin`, and `/usr/bin` (sevenzip only in the two Homebrew prefixes) — your `PATH` is ignored by design, so a tool installed elsewhere (for example `~/.local/bin`) will not be found.

## Building from Source

The Swift package lives in the `Fluxora/` subfolder, where `Package.swift` is located. Clone the repository and build with Swift Package Manager:

```bash
git clone https://github.com/RavinduNethsara248/Fluxora.git
cd Fluxora/Fluxora
swift build
```

To run during development, use `swift run FluxoraApp` from the same folder (the package has several executable products, so bare `swift run` is ambiguous). `swift run FluxoraCLI self-check` runs the core-logic checks, and `bash Scripts/build-app.sh` assembles `dist/Fluxora.app`. Only the Command Line Tools are needed; Xcode is not required.

## Command Line

See the [FluxoraCLI reference](docs/cli.md) for commands, options, examples, and exit codes.

## Tech Stack

- **Language:** Swift
- **UI Framework:** SwiftUI
- **Platform:** macOS (native app)
- **Networking:** URLSession / Foundation
- **Build System:** Swift Package Manager (Command Line Tools only, no Xcode)
- **CI:** GitHub Actions (`macos-latest`, `swift build` in the `Fluxora/` working directory)

## Architecture

Fluxora is a modular Swift Package. The package root is the `Fluxora/` subfolder:

```text
Fluxora/                  Swift package root (Package.swift)
  Sources/
    FluxoraApp/           SwiftUI app entry point and views
    FluxoraCore/                 Shared core models and utilities
    FluxoraEngine/               Download engine
    FluxoraStore/                Persistence and download store
    FluxoraBridge/               Bridging / integration layer
    FluxoraCLI/                  Command-line interface
    FluxoraDiscover/             Discovery features
    FluxoraMedia/                Media handling
    FluxoraOrganize/             File organization
    FluxoraTorrent/              Torrent support
    FluxoraHTTPFixture/   HTTP fixture executable (tests only)
    FluxoraHTTPFixtureSupport/  Loopback fixture server (tests only)
  Tests/                  Unit tests
  Extension/              App / browser extension code
  Resources/              App resources and icon assets
  Scripts/                Build and maintenance scripts
```

The package has 10 production targets, 2 test-fixture targets, and 9 test targets, with zero external Swift package dependencies. Download, storage, media, and torrent logic live in separate, independently testable targets.

## Roadmap

- [x] Browser extension / clipboard URL detection
- [x] Scheduled downloads
- [x] Bandwidth limiting and per-download speed controls
- [x] Categories and smart folders for downloads
- [x] Menu bar quick-add and progress view
- [ ] Localization

## Contributing

Contributions are welcome! Please read [CONTRIBUTING.md](CONTRIBUTING.md) and [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) before opening an issue or pull request. For security issues, see [SECURITY.md](SECURITY.md).

## Contributors

Thanks to everyone who has contributed to Fluxora!

[![Contributors](https://contrib.rocks/image?repo=RavinduNethsara248/Fluxora)](https://github.com/RavinduNethsara248/Fluxora/graphs/contributors)

## License

Fluxora is released under the [MIT License](LICENSE).

Copyright (c) 2026 Ravindu Nethsara Rajakulathilaka
