import FluxoraEngine
import Foundation
import Testing

// Phase 4 segment planning: pure logic, no network.

@Suite("Segment planner")
struct SegmentPlannerTests {

    private func ranges(
        _ plan: [SegmentRange]
    ) -> [(start: Int64, end: Int64)] {
        plan.map { ($0.start, $0.end) }
    }

    @Test func exactEvenSplit() {
        let plan = SegmentPlanner.plan(
            totalBytes: 1000, requestedSegments: 4, minSegmentBytes: 1
        )
        #expect(plan.count == 4)
        #expect(ranges(plan).map(\.start) == [0, 250, 500, 750])
        #expect(ranges(plan).map(\.end) == [250, 500, 750, 1000])
        #expect(plan.map(\.index) == [0, 1, 2, 3])
        #expect(plan.map(\.length) == [250, 250, 250, 250])
    }

    @Test func remainderGoesToFirstSegments() {
        // 1001 / 4 = 250 remainder 1: first segment gets +1.
        let plan = SegmentPlanner.plan(
            totalBytes: 1001, requestedSegments: 4, minSegmentBytes: 1
        )
        #expect(plan.map(\.length) == [251, 250, 250, 250])
        #expect(ranges(plan).map(\.start) == [0, 251, 501, 751])
        #expect(plan.last?.end == 1001)

        // 10 / 3 = 3 remainder 1.
        let three = SegmentPlanner.plan(
            totalBytes: 10, requestedSegments: 3, minSegmentBytes: 1
        )
        #expect(three.map(\.length) == [4, 3, 3])

        // 11 / 3 = 3 remainder 2: first two get +1.
        let eleven = SegmentPlanner.plan(
            totalBytes: 11, requestedSegments: 3, minSegmentBytes: 1
        )
        #expect(eleven.map(\.length) == [4, 4, 3])
    }

    @Test func sizesDifferByAtMostOneAndTileExactly() {
        for total in [Int64(1), 2, 3, 7, 100, 999, 1_000_000, 5_000_000_001] {
            for requested in [1, 2, 3, 4, 8, 16] {
                let plan = SegmentPlanner.plan(
                    totalBytes: total,
                    requestedSegments: requested,
                    minSegmentBytes: 1
                )
                #expect(!plan.isEmpty)
                #expect(plan.first?.start == 0)
                #expect(plan.last?.end == total)
                #expect(plan.reduce(0) { $0 + $1.length } == total)
                for (previous, next) in zip(plan, plan.dropFirst()) {
                    #expect(previous.end == next.start)
                    #expect(next.index == previous.index + 1)
                }
                let lengths = plan.map(\.length)
                if let smallest = lengths.min(), let largest = lengths.max() {
                    #expect(largest - smallest <= 1)
                }
            }
        }
    }

    @Test func minSegmentBytesReducesCount() {
        // 1000 bytes, minimum 300: at most 3 segments (1000/300).
        let plan = SegmentPlanner.plan(
            totalBytes: 1000, requestedSegments: 4, minSegmentBytes: 300
        )
        #expect(plan.count == 3)
        #expect(plan.map(\.length) == [334, 333, 333])

        // Exactly at the boundary keeps the requested count.
        let exact = SegmentPlanner.plan(
            totalBytes: 1200, requestedSegments: 4, minSegmentBytes: 300
        )
        #expect(exact.count == 4)
        #expect(exact.map(\.length) == [300, 300, 300, 300])

        // One byte below the boundary reduces the count.
        let below = SegmentPlanner.plan(
            totalBytes: 1199, requestedSegments: 4, minSegmentBytes: 300
        )
        #expect(below.count == 3)
    }

    @Test func totalSmallerThanSegmentsOrMinimum() {
        // Fewer bytes than requested segments: one byte each at most.
        let tiny = SegmentPlanner.plan(
            totalBytes: 3, requestedSegments: 16, minSegmentBytes: 1
        )
        #expect(tiny.count == 3)
        #expect(tiny.map(\.length) == [1, 1, 1])

        // Smaller than the minimum: still one whole-file segment.
        let small = SegmentPlanner.plan(
            totalBytes: 100, requestedSegments: 4, minSegmentBytes: 1_048_576
        )
        #expect(small.count == 1)
        #expect(small.first?.start == 0)
        #expect(small.first?.end == 100)
    }

    @Test func zeroAndNegativeTotalPlanEmpty() {
        #expect(SegmentPlanner.plan(
            totalBytes: 0, requestedSegments: 4, minSegmentBytes: 1
        ).isEmpty)
        #expect(SegmentPlanner.plan(
            totalBytes: -5, requestedSegments: 4, minSegmentBytes: 1
        ).isEmpty)
    }

    @Test func requestedCountClamped() {
        // Above the cap.
        let capped = SegmentPlanner.plan(
            totalBytes: 1_000_000, requestedSegments: 100, minSegmentBytes: 1
        )
        #expect(capped.count == SegmentPlanner.maxSegments)

        // Zero/negative requests mean one segment.
        for requested in [0, -1, -100] {
            let plan = SegmentPlanner.plan(
                totalBytes: 1000, requestedSegments: requested, minSegmentBytes: 1
            )
            #expect(plan.count == 1)
            #expect(plan.first?.length == 1000)
        }
    }

    @Test func httpRangeHeaderIsInclusive() {
        let plan = SegmentPlanner.plan(
            totalBytes: 1000, requestedSegments: 4, minSegmentBytes: 1
        )
        #expect(plan.map(\.httpRangeHeader) == [
            "bytes=0-249", "bytes=250-499", "bytes=500-749", "bytes=750-999",
        ])
    }

    @Test func beyondFourGigabytes() {
        let total: Int64 = 5_000_000_000
        let plan = SegmentPlanner.plan(
            totalBytes: total, requestedSegments: 4, minSegmentBytes: 1_048_576
        )
        #expect(plan.count == 4)
        #expect(plan.last?.end == total)
        #expect(plan[2].start == 2_500_000_000)
        #expect(plan[3].httpRangeHeader == "bytes=3750000000-4999999999")
    }
}
