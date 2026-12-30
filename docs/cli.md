# FluxoraCLI reference

`FluxoraCLI` is an internal developer interface for Fluxora, not a supported user-facing command line tool. Its commands and options can change without notice. Most people should use the Fluxora app instead.

This reference follows the built in help printed by `printHelp()` in `Fluxora/Sources/FluxoraCLI/main.swift`. Run `FluxoraCLI --help` to see the same text from the executable itself.

## Usage

```text
FluxoraCLI <command> [arguments] [options]
```

Running with no arguments, or with `--help` or `-h`, prints the help text. There is no bare URL shorthand, and no `help` or `version` command.

## Commands

| Command | Arguments | Description |
| --- | --- | --- |
| `download` | `<url> [options]` | Download a file or media item. |
| `add` | `<url> [options]` | Queue a download without running it. |
| `run` | none | Run queued downloads until the queue is empty. |
| `queue` | none | List queued items. |
| `list` | `[--limit N]` | List downloads. |
| `resume` | `<id>` | Resume a download by ID. |
| `cancel` | `<id>` | Cancel a download by ID. |
| `remove` | `<id>` | Remove a download by ID. |
| `media` | `<url> [options]` | Download media with yt-dlp. |
| `torrent` | `<magnet or .torrent file> [options]` | Download a torrent. |
| `discover` | `<url> [options]` | Discover media on a page without downloading. |
| `range` | `<url> <start> <end>` | Download a byte range, with the start and end as separate arguments. |
| `states` | `[--limit N]` | Show the state of downloads. |
| `self-check` | none | Run the engine self-check. |

There is no `pause` command.

## Download options

These options apply to `download` and `add`:

| Option | Description |
| --- | --- |
| `--name <file>` | Output file name. |
| `--segments <n>` | Number of segments. |
| `--audio` | Download audio only. |
| `--quality <best, 1080, 720, 480, audio>` | Media quality. |
| `--1080` | Shortcut for `--quality 1080`. |
| `--720` | Shortcut for `--quality 720`. |
| `--no-fast` | Disable fast downloads. |
| `--select-file=<index>` | Select a file from a torrent by index. |

## Other command options

| Option | Applies to | Description |
| --- | --- | --- |
| `--limit <N>` | `list`, `states` | Limit how many items are shown. |
| `--max-peers <N>` | `torrent` | Maximum number of peers. |
| `--dht` | `torrent` | Enable DHT. |
| `--pex` | `torrent` | Enable peer exchange. |

## Examples

```text
FluxoraCLI download https://example.com/file.zip --segments 8
FluxoraCLI media https://example.com/video --720
FluxoraCLI torrent "magnet:?xt=urn:btih:..." --max-peers 50 --dht
FluxoraCLI list --limit 20
FluxoraCLI states --limit 20
FluxoraCLI range https://example.com/file.zip 0 1048575
FluxoraCLI self-check
```

## Self-check

`self-check` runs the download engine self-check and prints the result. It exits with code 0 when the check passes and 70 when it fails.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Success. |
| 64 | Usage error, such as an unknown command or bad arguments. |
| 70 | The self-check failed, or a download failed. |
| 73 | A database error. |
| 75 | The download paused, or the database is in use by another process. |
