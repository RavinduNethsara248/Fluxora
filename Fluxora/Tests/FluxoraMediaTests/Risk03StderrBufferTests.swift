import Foundation
import Testing

@testable import FluxoraMedia

// RISK-03: stderr must be line-buffered like stdout.
// Pipe chunk boundaries respect neither lines nor
// UTF-8; per-chunk decoding dropped split characters
// and fragmented ERROR lines.
@Suite("RISK-03 media stderr buffering")
struct Risk03MediaStderrTests {
    @Test func errorLineSplitAcrossChunks() {
        var buffer = CappedLineBuffer()
        #expect(buffer.append(Data("ERR".utf8)).isEmpty)
        let lines = buffer.append(
            Data("OR: unable to download\n".utf8)
        )
        #expect(lines == ["ERROR: unable to download"])
        #expect(MediaStderrLineFilter.isInteresting(lines[0]))
    }

    @Test func utf8SplitAcrossChunksSurvives() {
        var buffer = CappedLineBuffer()
        let full = Data("ERROR: café fermé\n".utf8)
        // Split inside the two-byte é sequence.
        let split = full.count - 2
        #expect(buffer.append(full[..<split]).isEmpty)
        let lines = buffer.append(full[split...])
        #expect(lines == ["ERROR: café fermé"])
    }

    @Test func alreadyDownloadedSuffixSplit() {
        var buffer = CappedLineBuffer()
        let line = "[download] /tmp/a.mp4 has already "
            + "been downloaded"
        let bytes = Data((line + "\n").utf8)
        let split = bytes.count - 12
        #expect(buffer.append(bytes[..<split]).isEmpty)
        let lines = buffer.append(bytes[split...])
        #expect(lines == [line])
        #expect(MediaStderrLineFilter.isInteresting(lines[0]))
    }

    @Test func filterRejectsOrdinaryLines() {
        #expect(!MediaStderrLineFilter.isInteresting(
            "[download] 42.0% of 10.00MiB"
        ))
        #expect(MediaStderrLineFilter.isInteresting(
            "FILE: /tmp/a.mp4"
        ))
        #expect(MediaStderrLineFilter.isInteresting(
            "[#abc123 1.0MiB/2.0MiB(50%)]"
        ))
    }

    @Test func flushReturnsUnterminatedError() {
        var buffer = CappedLineBuffer()
        #expect(buffer.append(
            Data("ERROR: final words".utf8)
        ).isEmpty)
        let line = buffer.flush()
        #expect(line == "ERROR: final words")
        #expect(line.map(
            MediaStderrLineFilter.isInteresting
        ) == true)
    }
}
