# FluxoraCLI reference

This reference describes the `FluxoraCLI` executable as implemented in
`Fluxora/Sources/FluxoraCLI/main.swift`. Run `FluxoraCLI --help` for the
built in help text.

## Usage

```text
FluxoraCLI <command> [options]
FluxoraCLI <url> [options]        # shorthand for download
```

Running with no arguments, or with `help`, `--help`, or `-h`, prints help.
Running with `version`, `--version`, or `-v` prints the version. A first
argument that starts with `http` and is not a known command is treated as a
download URL.

## Commands

| Command | Arguments | Description |
| --- | --- | --- |
| `download` | `<url> [options]` | Download a file or media item. This is also the default for a bare URL. |
| `add` | `<url> [options]` | Add a download to the queue without starting it. |
| `run` | `[--limit N]` | Run queued downloads. |
| `queue` | none | List queued items. |
| `list` | `[--all] [--json]` | List downloads. `--all` includes completed items. `--json` prints JSON. |
| `pause` | `<id>` | Pause a download by ID. |
| `resume` | `<id>` | Resume a download by ID. |
| `cancel` | `<id>` | Cancel a download by ID. |
| `remove` | `<id>` | Remove a download by ID. |
| `media` | `<url> [options]` | Download media with yt-dlp. |
| `torrent` | `<magnet or .torrent> [options]` | Download a torrent. |
| `discover` | `<url>` | Discover downloadable media on a page. |
| `range` | `<url> <start-end>` | Download a byte range. |
| `states` | none | List download states. |
| `self-check` | none | Check CLI dependencies. |
| `help` | none | Print help. Aliases: `--help`, `-h`. |
| `version` | none | Print the version. Aliases: `--version`, `-v`. |

## Download options

These options apply to `download` and `add`, and to the bare URL shorthand.

| Option | Description |
| --- | --- |
| `--out <dir>`, `-o <dir>` | Output directory. |
| `--name <file>` | Output file name. |
| `--segments <n>` | Number of segments. |
| `--limit-rate <KBps>` | Rate limit in kilobytes per second. |
| `--media` | Treat the URL as media and use yt-dlp. |
| `--audio` | Download audio only. |
| `--quality <best, 1080, 720, 480, audio>` | Media quality. |
| `--1080` | Shortcut for `--quality 1080`. |
| `--720` | Shortcut for `--quality 720`. The parser accepts this, although the built in help does not list it. |
| `--playlist` | Download a whole playlist. |
| `--fast` | Use the fast preset. |
| `--no-fast` | Turn off the fast preset. The parser accepts this, although the built in help does not list it. |
| `--browser <name>` | Use cookies from a browser. |
| `--cookies <file>` | Use a cookies file. |
| `--subs` | Download subtitles. |
| `--thumb` | Embed the thumbnail. |
| `--at <time>` | Schedule the download. Examples: `02:00`, `2026-01-01T02:00`, `+2h`, `+30m`, `+1d`. |
| `--torrent` | Treat the input as a torrent. |
| `--select-file=<index>` | Select a file inside a torrent by index. The parser accepts this form, although the built in help does not list it. |

## Other command options

| Command | Option | Description |
| --- | --- | --- |
| `run` | `--limit <n>` | Limit how many queued downloads run. |
| `list` | `--all` | Include completed downloads. |
| `list` | `--json` | Print the list as JSON. |

## Examples

```bash
FluxoraCLI download https://example.com/file.zip --out ~/Downloads
FluxoraCLI https://example.com/file.zip
FluxoraCLI add https://example.com/file.zip --segments 8 --limit-rate 1024
FluxoraCLI media https://example.com/video --quality 720 --subs
FluxoraCLI torrent "magnet:?xt=urn:btih:..." --out ~/Downloads
FluxoraCLI queue
FluxoraCLI run --limit 3
FluxoraCLI list --all --json
FluxoraCLI pause <id>
FluxoraCLI resume <id>
FluxoraCLI discover https://example.com/page
FluxoraCLI range https://example.com/file.zip 0-1048575
FluxoraCLI states
FluxoraCLI self-check
```

## Exit codes

| Code | Meaning |
| --- | --- |
| `0` | The command completed. |
| `1` | The command failed, for example because of invalid input, a failed download, or a missing dependency. |
| `2` | The command was cancelled or interrupted. |

## Notes

- `media` and media downloads use yt-dlp. Run `FluxoraCLI self-check` to
  check CLI dependencies.
- The download options above are shared by `download`, `add`, and the bare
  URL shorthand because they use the same option parser.
