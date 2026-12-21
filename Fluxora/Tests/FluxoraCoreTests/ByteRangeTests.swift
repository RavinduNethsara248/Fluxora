import Testing
@testable import FluxoraCore

@Test func documentedExampleMatchesHalfOpenConvention() {
    // File size 1000, four segments:
    //   [0,250) [250,500) [500,750) [750,1000)
    // maps at the HTTP boundary to:
    //   bytes=0-249, bytes=250-499, bytes=500-749, bytes=750-999
    for (start, end, header) in [
        (Int64(0), Int64(250), "bytes=0-249"),
        (Int64(250), Int64(500), "bytes=250-499"),
        (Int64(500), Int64(750), "bytes=500-749"),
        (Int64(750), Int64(1000), "bytes=750-999"),
    ] {
        guard let range = DownloadByteRange(start: start, end: end) else {
            Issue.record("range \(start)-\(end) should be valid")
            continue
        }
        #expect(range.httpRangeHeader == header)
    }
}

@Test func negativeAndReversedRangesAreRejected() {
    #expect(DownloadByteRange(start: -1, end: 0) == nil)
    #expect(DownloadByteRange(start: 0, end: -1) == nil)
    #expect(DownloadByteRange(start: 10, end: 0) == nil)
    #expect(DownloadByteRange(start: 5, end: 3) == nil)
    #expect(DownloadByteRange(start: -5, end: -1) == nil)
}

@Test func zeroLengthRangesAreValidAndHeaderless() {
    guard let empty = DownloadByteRange(start: 0, end: 0) else {
        Issue.record("zero-length range must be constructable")
        return
    }
    #expect(empty.isEmpty)
    #expect(empty.length == 0)
    #expect(empty.httpRangeHeader == nil)
    // A zero-byte file must never produce an HTTP range request:
    // planning returns nil (no segments) rather than a fake empty plan.
    #expect(ByteRangePlanning.split(totalBytes: 0, count: 1) == nil)
}

@Test func rangesBeyondFourGigabytes() {
    let giga = Int64(1_000_000_000)
    guard let range = DownloadByteRange(start: 4 * giga, end: 4 * giga + 1) else {
        Issue.record("offsets beyond 4 GB must be representable")
        return
    }
    #expect(range.length == 1)
    #expect(range.httpRangeHeader == "bytes=4000000000-4000000000")
}

@Test func overflowCheckedHelpers() {
    #expect(DownloadByteRange.checkedAdd(Int64.max, 1) == nil)
    #expect(DownloadByteRange.checkedSubtract(0, 1) == -1) // negative is representable; only overflow returns nil
    #expect(DownloadByteRange.checkedSubtract(Int64.min, 1) == nil) // true overflow
    #expect(DownloadByteRange.checkedAdd(Int64.max - 1, 1) == Int64.max)
    #expect(DownloadByteRange.checkedSubtract(5, 5) == 0)
}

@Test func containmentAndOverlap() {
    let outer = DownloadByteRange(start: 0, end: 100)
    let inner = DownloadByteRange(start: 10, end: 20)
    let sibling = DownloadByteRange(start: 20, end: 30)
    let straddler = DownloadByteRange(start: 5, end: 105)
    let empty = DownloadByteRange(start: 42, end: 42)

    #expect(outer!.contains(inner!))
    #expect(outer!.contains(sibling!))
    #expect(!inner!.contains(outer!))
    #expect(outer!.overlaps(straddler!))
    #expect(!sibling!.overlaps(inner!)) // boundary-touching: no shared byte
    // Empty intervals share no bytes with anything: they are the identity
// for disjointness checks.
    #expect(!outer!.overlaps(empty!))
}

@Test func splitTilesWithoutGapsOrOverlaps() {
    let totals: [Int64] = [1, 2, 3, 4, 7, 8, 1_000, 5_000, 1 << 20, 1 << 30 + 7]
    let counts = [1, 2, 3, 4, 5, 8, 16]
    for total in totals {
        for count in counts {
            guard let ranges = ByteRangePlanning.split(totalBytes: total, count: count) else {
                Issue.record("split failed for total=\(total) count=\(count)")
                continue
            }
            #expect(ranges.count == count)
            #expect(ranges.first?.start == 0)
            #expect(ranges.last?.end == total)
            for i in 0..<(ranges.count - 1) {
                #expect(ranges[i].end == ranges[i + 1].start, "gap at index \(i)")
                #expect(!ranges[i].overlaps(ranges[i + 1]), "overlap at index \(i)")
            }
            let summed = ranges.reduce(Int64(0)) { $0 + $1.length }
            #expect(summed == total)
        }
    }
}

@Test func splitRejectsInvalidInputs() {
    #expect(ByteRangePlanning.split(totalBytes: -1, count: 4) == nil)
    #expect(ByteRangePlanning.split(totalBytes: 100, count: 0) == nil)
    #expect(ByteRangePlanning.split(totalBytes: 0, count: 4) == nil)
}

@Test func splitLengthDistributionIsBalanced() {
    // 1000 bytes, 4 segments: [250, 250, 250, 250].
    let even = ByteRangePlanning.split(totalBytes: 1000, count: 4)!
    #expect(even.map(\.length) == [250, 250, 250, 250])
    // 1000 bytes, 3 segments: remainder 1 -> [334, 333, 333].
    let odd = ByteRangePlanning.split(totalBytes: 1000, count: 3)!
    #expect(odd.map(\.length) == [334, 333, 333])
}

@Test func splitHoldsUpToMaxInt64() {
    guard let ranges = ByteRangePlanning.split(totalBytes: Int64.max, count: 2) else {
        Issue.record("split must support Int64.max totals")
        return
    }
    #expect(ranges.last?.end == Int64.max)
}

@Test func deterministicRandomizedPropertyTests() {
    // Seeded PRNG so any failure is reproducible.
    var state: UInt64 = 0x9E3779B97F4A7C15
    func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }

    for _ in 0..<500 {
        let total = Int64(next() % 100_000)
        let count = Int(next() % 16) + 1
        guard total > 0, let ranges = ByteRangePlanRandom(total: total, count: count) else {
            continue
        }
        // Invariants: tiling, lengths, header form.
        #expect(ranges.count == count)
        #expect(ranges.first!.start == 0)
        #expect(ranges.last!.end == total)
        for i in 0..<(ranges.count - 1) {
            #expect(ranges[i].end == ranges[i + 1].start)
        }
        for range in ranges {
            guard let header = range.httpRangeHeader else {
                #expect(range.isEmpty)
                continue
            }
            let prefix = "bytes="
            #expect(header.hasPrefix(prefix))
        }
        // No range's header may reference a byte outside the file.
        for range in ranges where range.length > 0 {
            guard let header = range.httpRangeHeader else { continue }
            let body = header.dropFirst(6).split(separator: "-")
            #expect(body.count == 2)
            guard let lo = Int64(body[0]), let hi = Int64(body[1]) else { continue }
            #expect(lo == range.start)
            #expect(hi == range.end - 1)
            #expect(hi < total)
        }
    }
}

// Local helper so the randomized test has a single, auditable plan
// path. Mirrors ByteRangePlanning.split semantics for total > 0.
private func ByteRangePlanRandom(total: Int64, count: Int) -> [DownloadByteRange]? {
    ByteRangePlanning.split(totalBytes: total, count: count)
}
