# Fluxora

A native macOS download manager in Swift — segmented,
resumable downloads with a priority queue, in a small SwiftUI
app (~1.5 MB) plus a CLI. Zero external Swift package
dependencies (media/torrent features use external tools,
below).

**Personal-use project.** Fluxora is built for the owner's own
Mac, compiled with Command Line Tools only (no Xcode), and
ad-hoc signed. It is not notarized or distributed through the
App Store; copied to another Mac, Gatekeeper will warn on
first launch (approve via System Settings → Privacy &
Security → Open Anyway, or right-click → Open on older
macOS; do not disable Gatekeeper).

## Features

- Segmented parallel downloads (1–16 segments) with safe
  fallback to sequential when a server doesn't support ranges
  — bytes from different file versions are never mixed
- Pause / resume / cancel, crash recovery (quit mid-download
  and it resumes where it left off; paused stays paused)
- Priority queue with scheduling, automatic retry of
  transient failures, concurrency limit
- SHA-256 verification, collision-safe filenames (never
  overwrites an existing file), filename sanitization
- Native SwiftUI interface: progress, speed + ETA,
  drag-and-drop a link onto the window, settings (default
  folder, max concurrent), dock badge for active downloads
- Media downloads (v1.1): video/audio from media pages via
  the external yt-dlp + ffmpeg tools (not bundled;
  `brew install yt-dlp ffmpeg`) — best/720p MP4, MP3, M4A,
  playlists.
- Torrents (v1.2): magnet links and .torrent files via the
  external aria2 tool (not bundled; `brew install aria2`) —
  peers/seeds/speed/ETA, resume via aria2 control file,
  seeding off by default.
- Advanced (v1.3): speed limit for media/torrent
  downloads, optional auto-categorization into subfolders,
  history CSV export, clear completed.
- Speed + batch (v1.5): dynamic work-stealing segments
  (fast connections steal the tail of slow segments),
  faster start probe, paste-many-links batch add,
  completion notifications, scheduled-start picker.
- Torrent file picker (choose files before downloading),
  optional archive auto-extract, speed limit now also
  throttles regular downloads, menu-bar mini mode
- UI remake (v1.7): sidebar filters with counts, search,
  summary strip, card rows with file-type icons and state
  pills, grouped Settings, Cmd+N / Cmd+,
- Security fix pack (v1.9.0, Phase 22): quarantine mark
  on finished downloads, enforced single database owner
  (app read-only / CLI mutating commands refuse when the
  other owns it; `list`/`queue` read-only), bounded
  archive extraction (quota/timeout/max 2), clipboard
  banner ignores concealed content and masks queries,
  seeding toggle resets per torrent, playlist cap 100.
- Hardening (v1.10.0, Phase 23): tool-reported file
  paths contained to the destination folder, zip-slip
  pre-validation on extraction, plain-http executable
  links warn + confirm (Add sheet / clipboard / batch;
  CLI warns on stderr), Discover shows filename/size/
  destination before downloading (no auto browser-open
  on failure), sanitized + burst-coalesced
  notifications, 10 MB .torrent cap, hardened-runtime
  ad-hoc signing.
- Mega-pack (v1.11.0, Phase 24): Chrome/Firefox
  extension (right-click "Download with Fluxora",
  popup, optional download interception off by
  default; every send shows a confirmation sheet in
  Fluxora first), media/torrent jobs persist across
  restarts (interrupted jobs offer Resume, seeding
  still off), bandwidth schedule (cap by time of
  day), optional mirror URL tried once on hard
  failure, 403/429 retry with backoff, keyboard
  shortcuts sheet (Cmd+/), drag completed files out
  of rows, download detail sheet, tool version
  warnings with `brew upgrade` hints.
- CLI with the same engine and database
- SQLite persistence (system SQLite3, WAL mode)

## Build and run (no Xcode)

Requirements: macOS 14+, Command Line Tools (Swift 6).

```bash
swift build              # debug build (app, CLI, fixture)
swift test               # 890 tests
Scripts/build-app.sh     # release build + dist/Fluxora.app
open dist/Fluxora.app
cp -R dist/Fluxora.app /Applications/   # keep it
```

`build-app.sh` assembles the `.app` bundle (icon from
`Resources/AppIcon.iconset` via `iconutil`), ad-hoc signs
it, and verifies the signature
(`codesign --verify --deep --strict`, failing the build
if verification fails). Signing opts into the hardened
runtime (`--options runtime`, Phase 23); still ad-hoc,
still not notarization.

## CLI

```bash
FluxoraCLI download <url> [--to <dir>] [--sha256 <hex>]
                          [--segments <n>] [--db <path>]
FluxoraCLI add <url> [--to <dir>] [--priority <n>]
                     [--at <ISO8601|+90s|+5m|+2h>] [...]
FluxoraCLI run [--max-concurrent <n>]   # process the queue
FluxoraCLI queue                        # queued/active/paused
FluxoraCLI list                         # all recorded downloads
FluxoraCLI resume <id>                  # id may be a prefix
FluxoraCLI cancel <id>                  # partial deleted
FluxoraCLI remove <id>                  # record only; file kept
FluxoraCLI media <url> [--audio | --720] [--playlist]
                                        # video/audio via yt-dlp
FluxoraCLI torrent <magnet|.torrent> [--seed-minutes <n>]
                     [--show-files | --select-file 1,3]
                                        # torrent via aria2
FluxoraCLI self-check                   # core-logic checks
FluxoraCLI --version
```

Ctrl-C during `download`/`run` pauses (exit 75); Ctrl-C again
cancels. Exit codes: 0 success, 64 usage error, 70 failure,
73 database could not be locked (filesystem error),
75 paused or database owned by another Fluxora process.

## Data

Database: `~/Library/Application Support/Fluxora/fluxora.sqlite3`
(unless `--db` is given). App and CLI share it under an
enforced single-owner lock (Phase 22): a second app window
opens read-only, mutating CLI commands refuse while the
app owns it (exit 75), and `list`/`queue` are read-only.
Partial downloads are hidden files next to the destination
(`.<filename>.fluxora-partial-<id>`), kept on pause/transient
failure, deleted on cancel/hard failure.

## Architecture

Swift package (swift-tools 6.0, Swift 6 strict concurrency,
macOS 14), system frameworks only:

| Target | Role |
|---|---|
| `FluxoraCore` | Domain types, state machine, byte ranges |
| `FluxoraStore` | SQLite persistence, schema migrations |
| `FluxoraEngine` | Sequential/segmented/resumable engines, queue |
| `FluxoraMedia` | yt-dlp/ffmpeg discovery, progress parsing, runner |
| `FluxoraTorrent` | aria2c discovery, magnet parsing, progress parsing, runner |
| `FluxoraDiscover` | Internet Archive + Project Gutenberg search/parsers |
| `FluxoraBridge` | Browser-extension / URL-scheme bridge |
| `FluxoraOrganize` | Categories, job persistence, archive extraction |
| `FluxoraApp` | SwiftUI interface |
| `FluxoraCLI` | Command-line interface |
| `FluxoraHTTPFixture` | Fixture executable (tests only, never bundled) |
| `FluxoraHTTPFixtureSupport` | Loopback test server (tests only, never bundled) |

## Testing

890 Swift Testing tests (41 core + 93 fixture + 273 engine +
44 store + 106 media + 133 torrent + 108 organize +
49 discover + 43 bridge), including a
deterministic
loopback HTTP fixture
server with 71 scenarios (ranges, truncation, redirects,
changed representations, server errors…). No third-party
sites are contacted by tests.

## Limitations

- Personal use: ad-hoc signing, no notarization/App Store,
  no auto-updates, no open-at-login
- URLs with embedded credentials are rejected (no
  authenticated-download mechanism yet)
- Downloads that cannot segment (unknown size, ranges
  unavailable, or a weak/missing ETag) cannot resume from
  progress: pausing discards the downloaded portion after
  a warning, and Resume restarts from the beginning
- External tools are searched only in fixed locations:
  yt-dlp/ffmpeg/aria2c in /opt/homebrew/bin,
  /usr/local/bin and /usr/bin; optional sevenzip
  (≥ 25.00, .7z/.rar) in the Homebrew prefixes only.
  PATH is ignored by design

## License

MIT. See LICENSE.

Fast media downloads (parallel fragments + aria2), adaptive segment counts, and clipboard link detection included.

## Browser extension (Chrome)

1. Open `chrome://extensions`, enable Developer mode.
2. "Load unpacked" and select the `Extension/Chrome`
   folder in this repository.
3. Right-click any link/media/page -> "Download with
   Fluxora", or use the toolbar popup. Fluxora always
   shows a confirmation sheet before downloading.
   Download interception is off unless you enable it
   in the popup.

Firefox: `about:debugging` -> Load Temporary Add-on ->
`Extension/Firefox/manifest.json` (temporary; removed
on restart).
