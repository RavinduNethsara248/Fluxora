# FluxoraCLI reference

`FluxoraCLI` is an internal developer interface for Fluxora, not a supported user-facing command line tool. Its commands and options can change without notice. Most people should use the Fluxora app instead.

This reference follows the built in help printed by `printHelp()` in `Fluxora/Sources/FluxoraCLI/main.swift`. Run `FluxoraCLI --help` to see the same text from the executable itself.

## Usage

```text
FluxoraCLI <command> [arguments] [options]
```

Running with no arguments, or with `--help` or `-h`, prints the help text. `--version` or `-v` prints the version, and a bare `http` or `https` URL is shorthand for `download`.

## Global option

| Option | Description |
| --- | --- |
| `--db <path>` | SQLite database path. The default is `~/Library/Application Support/Fluxora/fluxora.sqlite3`. |

Only one process owns the database at a time. While the app, or another CLI, owns it, `download`, `resume`, `cancel`, `remove`, `add` and `run` refuse to start. `list` and `queue` are read only and always work, without crash recovery.

## Commands

### download

```text
FluxoraCLI download <url> [--to <directory>] [--sha256 <hex>]
    [--segments <n>] [--db <path>]
```

Downloads now and waits until it finishes. A media page URL is routed to the media download automatically, at the best quality, as MP4. Ctrl-C cancels, and re-running resumes.

| Option | Description |
| --- | --- |
| `--to <directory>` | Destination directory. The default is `~/Downloads`. |
| `--sha256 <hex>` | Expected SHA-256 of the finished file. The download fails if it does not match. |
| `--segments <n>` | Parallel segments, from 1 to 16. The default is 8. |

### add

```text
FluxoraCLI add <url> [<url> ...] [--to <directory>]
    [--sha256 <hex>] [--segments <n>] [--priority <0-2>]
    [--at "yyyy-MM-dd HH:mm"] [--db <path>]
```

Queues one or more downloads without starting them. It takes the same `--to`, `--sha256` and `--segments` options as `download`, plus:

| Option | Description |
| --- | --- |
| `--priority <0-2>` | Queue priority. |
| `--at "yyyy-MM-dd HH:mm"` | Schedule for a local date and time, for example `--at "2026-01-15 09:30"`. |

### run

```text
FluxoraCLI run [--max-concurrent <n>] [--db <path>]
```

Runs queued downloads until the queue is empty. `--max-concurrent <n>` sets how many downloads run at once, and the default is 3.

### list and queue

```text
FluxoraCLI list [--db <path>]
FluxoraCLI queue [--db <path>]
```

`list` shows all downloads. `queue` shows queued downloads only. Both are read only.

### resume, cancel and remove

```text
FluxoraCLI resume <id> [--db <path>]
FluxoraCLI cancel <id> [--db <path>]
FluxoraCLI remove <id> [--db <path>]
```

`resume` resumes the download with that ID, `cancel` cancels it, and `remove` removes it. There is no `pause` command.

### media

```text
FluxoraCLI media <url> [--to <directory>] [--audio]
    [--quality <height>] [--720] [--no-fast] [--playlist]
```

Downloads video or audio through yt-dlp. The default is the best video, as MP4, using the fast path. It needs yt-dlp and ffmpeg, so see the README for setup. Ctrl-C cancels, and re-running resumes.

| Option | Description |
| --- | --- |
| `--to <directory>` | Destination directory. |
| `--audio` | Download MP3 audio instead of video. |
| `--quality <height>` | Maximum video height. Allowed values are 144, 240, 360, 480, 720, 1080, 1440 and 2160. |
| `--720` | Shortcut for `--quality 720`. |
| `--no-fast` | Do not use the fast path. |
| `--playlist` | Download the whole playlist instead of a single item. |

### torrent

```text
FluxoraCLI torrent <magnet|.torrent> [--to <directory>]
    [--seed-minutes <n>] [--select-file <1,3>]
FluxoraCLI torrent --show-files <magnet|.torrent>
```

Downloads a torrent through aria2, which needs aria2c, so see the README for setup. By default there is no seeding after completion, and all files are downloaded.

| Option | Description |
| --- | --- |
| `--to <directory>` | Destination directory. |
| `--seed-minutes <n>` | Minutes to seed after completion. The default is no seeding. |
| `--select-file <1,3>` | Download only the listed file numbers, as shown by `--show-files`. |
| `--show-files` | List the files inside a torrent with their numbers and sizes, then exit. For a magnet link the list is fetched from peers, metadata only, taking up to about 60 seconds. |

Ctrl-C cancels, and re-running resumes.

### discover

```text
FluxoraCLI discover <query> [--source archive|gutenberg]
```

Searches the Internet Archive, which is the default source, or Project Gutenberg. It prints results with download and detail URLs. Only authorised sources are searched.

### self-check

```text
FluxoraCLI self-check
```

Runs the built in checks. It makes no network requests and downloads nothing.

### states

```text
FluxoraCLI states
```

Lists the download states the CLI knows about.

### range

```text
FluxoraCLI range <url> <start> <end>
```

Fetches the byte range from `<start>` to `<end>` of a URL and prints the response headers, which is useful for checking whether a server supports ranged requests.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Success. |
| 64 | Usage error. |
| 70 | Self-check or download failure. |
| 73 | The database could not be locked, a filesystem error. Retrying will not help. |
| 75 | The download was paused, so resume it later, or the database is owned by another Fluxora process, so retry later. |

## Examples

```sh
FluxoraCLI download https://example.com/file.zip --to ~/Downloads --segments 4
FluxoraCLI add https://example.com/a.zip https://example.com/b.zip --priority 1 --at "2026-01-15 09:30"
FluxoraCLI run --max-concurrent 2
FluxoraCLI list
FluxoraCLI queue
FluxoraCLI media https://example.com/watch --720
FluxoraCLI torrent --show-files "magnet:?xt=urn:btih:..."
FluxoraCLI torrent "magnet:?xt=urn:btih:..." --select-file 1,3 --seed-minutes 10
FluxoraCLI discover "pride and prejudice" --source gutenberg
FluxoraCLI states
FluxoraCLI range https://example.com/file.zip 0 1023
```
