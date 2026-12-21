import FluxoraOrganize
import Foundation
import Testing

// Phase 24 organize: persisted media/torrent jobs
// codec + cap + sanitize, bandwidth schedule windows,
// external-tool version floors.

private func mediaJob(
    createdAt: Date,
    state: PersistedJobState = .completed,
    url: String = "https://example.com/watch?v=1",
    destination: String = "/Users/test/Downloads"
) -> PersistedMediaJob {
    PersistedMediaJob(
        id: UUID(),
        urlString: url,
        formatRawValue: "video720",
        playlist: false,
        destinationPath: destination,
        title: "A video",
        state: state,
        createdAt: createdAt
    )
}

private func torrentJob(
    createdAt: Date,
    state: PersistedJobState = .interrupted,
    kind: String = "magnet",
    value: String =
        "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
) -> PersistedTorrentJob {
    PersistedTorrentJob(
        id: UUID(),
        sourceKind: kind,
        sourceValue: value,
        destinationPath: "/Users/test/Downloads",
        title: "A torrent",
        state: state,
        selectedFileIndices: [3, 1, 1, -2],
        createdAt: createdAt
    )
}

@Suite("Persisted jobs codec (Phase 24)")
struct Phase24PersistedJobsTests {
    @Test func roundTripPreservesJobs() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let file = PersistedJobsFile(
            media: [mediaJob(createdAt: date)],
            torrents: [torrentJob(createdAt: date)]
        )
        let data = try JobPersistence.encode(file)
        let decoded = JobPersistence.decode(data)
        #expect(decoded?.media.count == 1)
        #expect(decoded?.torrents.count == 1)
        #expect(
            decoded?.media.first?.urlString
                == "https://example.com/watch?v=1"
        )
        #expect(
            decoded?.media.first?.formatRawValue
                == "video720"
        )
        // Selected indices are normalized on decode.
        #expect(
            decoded?.torrents.first?
                .selectedFileIndices == [1, 3]
        )
    }

    @Test func seedingIsNotPersisted() throws {
        // There is no seed field to encode: a resumed
        // torrent can never inherit seeding (Phase 22
        // opt-in-per-download, Phase 24 restore rule).
        let file = PersistedJobsFile(
            torrents: [torrentJob(createdAt: Date())]
        )
        let data = try JobPersistence.encode(file)
        let text = String(
            data: data, encoding: .utf8
        ) ?? ""
        #expect(!text.lowercased().contains("seed"))
    }

    @Test func corruptAndWrongVersionTolerated() {
        #expect(
            JobPersistence.decode(Data("not json".utf8))
                == nil
        )
        #expect(JobPersistence.decode(Data()) == nil)
        let future = PersistedJobsFile(version: 99)
        let data = try? JobPersistence.encode(future)
        #expect(data != nil)
        #expect(
            data.flatMap(JobPersistence.decode) == nil
        )
    }

    @Test func oversizeFileRejected() {
        let big = Data(
            count: JobPersistence.maxFileBytes + 1
        )
        #expect(JobPersistence.decode(big) == nil)
    }

    @Test func invalidEntriesDroppedSiblingsKept()
        throws
    {
        let date = Date()
        let file = PersistedJobsFile(
            media: [
                mediaJob(createdAt: date),
                mediaJob(
                    createdAt: date,
                    destination: "relative/path"
                ),
                mediaJob(createdAt: date, url: ""),
            ],
            torrents: [
                torrentJob(createdAt: date),
                torrentJob(
                    createdAt: date, kind: "carrierPigeon"
                ),
            ]
        )
        let decoded = JobPersistence.decode(
            try JobPersistence.encode(file)
        )
        #expect(decoded?.media.count == 1)
        #expect(decoded?.torrents.count == 1)
    }

    @Test func capKeepsNewestHundredAcrossLists() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var media: [PersistedMediaJob] = []
        var torrents: [PersistedTorrentJob] = []
        // 80 media (oldest) + 80 torrents (newest).
        for index in 0..<80 {
            media.append(mediaJob(
                createdAt: base.addingTimeInterval(
                    Double(index)
                )
            ))
            torrents.append(torrentJob(
                createdAt: base.addingTimeInterval(
                    Double(1000 + index)
                )
            ))
        }
        let capped = JobPersistence.capped(
            PersistedJobsFile(
                media: media, torrents: torrents
            )
        )
        #expect(
            capped.media.count + capped.torrents.count
                == JobPersistence.maxJobs
        )
        #expect(capped.torrents.count == 80)
        #expect(capped.media.count == 20)
        // The 20 kept media are the newest media.
        #expect(
            capped.media.first?.createdAt
                == base.addingTimeInterval(60)
        )
    }

    @Test func runningRestoresAsInterrupted() {
        #expect(
            PersistedJobState.running.restored
                == .interrupted
        )
        #expect(
            PersistedJobState.interrupted.restored
                == .interrupted
        )
        #expect(
            PersistedJobState.completed.restored
                == .completed
        )
        #expect(
            PersistedJobState.failed.restored == .failed
        )
        #expect(
            PersistedJobState.cancelled.restored
                == .cancelled
        )
    }
}

@Suite("Bandwidth schedule (Phase 24)")
struct Phase24BandwidthScheduleTests {
    @Test func daytimeWindow() {
        let schedule = BandwidthSchedule(
            enabled: true, startHour: 9, endHour: 17,
            cap: .kb512
        )
        #expect(!schedule.isCapActive(hour: 8))
        #expect(schedule.isCapActive(hour: 9))
        #expect(schedule.isCapActive(hour: 16))
        #expect(!schedule.isCapActive(hour: 17))
    }

    @Test func overnightWindowWrapsMidnight() {
        let schedule = BandwidthSchedule(
            enabled: true, startHour: 22, endHour: 6,
            cap: .kb512
        )
        #expect(schedule.isCapActive(hour: 22))
        #expect(schedule.isCapActive(hour: 23))
        #expect(schedule.isCapActive(hour: 0))
        #expect(schedule.isCapActive(hour: 5))
        #expect(!schedule.isCapActive(hour: 6))
        #expect(!schedule.isCapActive(hour: 12))
        #expect(!schedule.isCapActive(hour: 21))
    }

    @Test func disabledOffAndEmptyNeverActive() {
        #expect(!BandwidthSchedule(
            enabled: false, startHour: 0, endHour: 23,
            cap: .kb512
        ).isCapActive(hour: 12))
        #expect(!BandwidthSchedule(
            enabled: true, startHour: 0, endHour: 23,
            cap: .off
        ).isCapActive(hour: 12))
        // Start == end is an empty window, not all day.
        #expect(!BandwidthSchedule(
            enabled: true, startHour: 22, endHour: 22,
            cap: .kb512
        ).isCapActive(hour: 22))
    }

    @Test func hoursClampedAndNormalized() {
        let schedule = BandwidthSchedule(
            enabled: true, startHour: -3, endHour: 99,
            cap: .kb512
        )
        #expect(schedule.startHour == 0)
        #expect(schedule.endHour == 23)
        #expect(schedule.isCapActive(hour: 24 + 12))
        #expect(schedule.isCapActive(hour: -12))
    }

    @Test func scheduleOnlyTightensGlobalLimit() {
        let schedule = BandwidthSchedule(
            enabled: true, startHour: 22, endHour: 6,
            cap: .mb1
        )
        // No global limit: schedule cap applies.
        #expect(
            schedule.effectiveLimitBytesPerSecond(
                hour: 23, base: .off
            ) == SpeedLimit.mb1.bytesPerSecond
        )
        // Looser global limit: schedule wins (lower).
        #expect(
            schedule.effectiveLimitBytesPerSecond(
                hour: 23, base: .mb5
            ) == SpeedLimit.mb1.bytesPerSecond
        )
        // Tighter global limit: global wins — the
        // schedule never loosens it.
        #expect(
            schedule.effectiveLimitBytesPerSecond(
                hour: 23, base: .kb256
            ) == SpeedLimit.kb256.bytesPerSecond
        )
        // Outside the window: global limit unchanged.
        #expect(
            schedule.effectiveLimitBytesPerSecond(
                hour: 12, base: .off
            ) == nil
        )
        #expect(
            schedule.effectiveLimitBytesPerSecond(
                hour: 12, base: .kb256
            ) == SpeedLimit.kb256.bytesPerSecond
        )
    }
}

@Suite("Tool version floors (Phase 24)")
struct Phase24ToolVersionTests {
    @Test func parsesRealBanners() {
        #expect(
            ToolVersionCheck.parseVersion(
                from: "2026.12.12"
            ) == [2026, 12, 12]
        )
        #expect(
            ToolVersionCheck.parseVersion(
                from: "aria2 version 1.37.0"
            ) == [1, 37, 0]
        )
        #expect(
            ToolVersionCheck.parseVersion(
                from: "ffmpeg version 7.1.1 Copyright (c)"
            ) == [7, 1, 1]
        )
        #expect(
            ToolVersionCheck.parseVersion(
                from: "ffmpeg version n7.1"
            ) == [7, 1]
        )
        #expect(
            ToolVersionCheck.parseVersion(
                from: "no version here"
            ) == nil
        )
        #expect(
            ToolVersionCheck.parseVersion(from: "")
                == nil
        )
    }

    @Test func compareWithMissingComponents() {
        #expect(!ToolVersionCheck.isBelow(
            [1, 36], floor: "1.36.0"
        ))
        #expect(ToolVersionCheck.isBelow(
            [1, 35, 9], floor: "1.36.0"
        ))
        #expect(!ToolVersionCheck.isBelow(
            [2024, 1, 1], floor: "2024.01.01"
        ))
        #expect(ToolVersionCheck.isBelow(
            [2023, 12, 31], floor: "2024.01.01"
        ))
        #expect(
            ToolVersionCheck.isBelowFloor(
                banner: "garbage", floor: "6.0"
            ) == nil
        )
    }

    @Test func warningsOnlyForStaleProbedTools() {
        let warnings = ToolVersionCheck.warnings(
            ytDlpBanner: "2023.06.22",
            aria2Banner: "aria2 version 1.37.0",
            ffmpegBanner: nil
        )
        #expect(warnings.count == 1)
        #expect(warnings.first?.toolName == "yt-dlp")
        #expect(
            warnings.first?.foundVersion == "2023.6.22"
        )
        #expect(
            warnings.first?.upgradeCommand
                == "brew upgrade yt-dlp"
        )
        // Current tools: no warnings. Missing tools
        // (nil banner): no warnings either.
        #expect(ToolVersionCheck.warnings(
            ytDlpBanner: "2026.12.12",
            aria2Banner: "aria2 version 1.37.0",
            ffmpegBanner: "ffmpeg version 7.1.1"
        ).isEmpty)
        #expect(ToolVersionCheck.warnings(
            ytDlpBanner: nil,
            aria2Banner: nil,
            ffmpegBanner: nil
        ).isEmpty)
    }

    @Test func aria2WarningUsesAria2Formula() {
        let warnings = ToolVersionCheck.warnings(
            ytDlpBanner: nil,
            aria2Banner: "aria2 version 1.35.0",
            ffmpegBanner: "ffmpeg version 5.1.2"
        )
        #expect(warnings.count == 2)
        #expect(
            warnings.first?.upgradeCommand
                == "brew upgrade aria2"
        )
        #expect(warnings.last?.toolName == "ffmpeg")
    }
}
