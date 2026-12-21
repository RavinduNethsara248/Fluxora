# Fluxora

![Platform](https://img.shields.io/badge/platform-macOS-blue) ![Swift](https://img.shields.io/badge/Swift-5.9+-orange) ![SwiftUI](https://img.shields.io/badge/UI-SwiftUI-blue) ![License](https://img.shields.io/badge/license-MIT-green) ![Release](https://img.shields.io/badge/release-v1.16.0-brightgreen)

**Fluxora** is a native macOS download manager built with SwiftUI. It provides a fast, clean, and familiar Mac experience for downloading files, tracking progress, and organizing completed downloads.

## Features

- Native SwiftUI interface designed for macOS
- Add downloads by URL and monitor live progress
- Pause, resume, and cancel downloads
- Download queue with concurrent download management
- Speed, file size, and remaining-time indicators
- Organized download history and completed-downloads view
- Reveal downloaded files in Finder
- Lightweight, fast, and privacy-respecting - no account required

## Installation

1. Go to the [Releases](https://github.com/RavinduNethsara248/Fluxora/releases) page.
2. Download the latest Fluxora release (v1.16.0) for macOS.
3. Open the downloaded archive/app and move **Fluxora.app** to your **Applications** folder.
4. Launch Fluxora from Applications or Spotlight. If macOS asks for confirmation on first launch, right-click the app and choose **Open**.

> Requirements: macOS 13 Ventura or later (recommended).

## Building from Source

Clone the repository and build with Swift Package Manager:

```bash
git clone https://github.com/RavinduNethsara248/Fluxora.git
cd Fluxora
swift build
```

To run during development, use `swift run`. Alternatively, open the project in Xcode, select the Fluxora scheme, and press **Run** (Cmd+R).

## Tech Stack

- **Language:** Swift
- **UI Framework:** SwiftUI
- **Platform:** macOS (native app)
- **Networking:** URLSession / Foundation
- **Build System:** Swift Package Manager and Xcode
- **CI:** GitHub Actions (`macos-latest`, `swift build`)

## Roadmap

- [ ] Browser extension / clipboard URL detection
- [ ] Scheduled downloads
- [ ] Bandwidth limiting and per-download speed controls
- [ ] Categories and smart folders for downloads
- [ ] Menu bar quick-add and progress view
- [ ] Localization

## Contributing

Contributions are welcome! Please read [CONTRIBUTING.md](CONTRIBUTING.md) before opening an issue or pull request.

## License

Fluxora is released under the [MIT License](LICENSE).

Copyright (c) 2026 Ravindu Nethsara Rajakulathilaka
