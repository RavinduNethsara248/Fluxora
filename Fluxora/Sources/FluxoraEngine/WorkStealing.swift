import Foundation

// MARK: - Dynamic work-stealing (Phase 14)
//
// A stored segment plan is fixed (Phase 5 persistence), but within
// one run a segment's *remaining* range may be split dynamically:
// when a worker finishes its part and another part still has a
// large unwritten remainder, the idle worker steals the tail half
// of the largest remainder and fetches it in parallel. Splits are
// recursive (a stolen tail can itself be split), so a single slow
// connection cannot hold the whole download hostage.
//
// Safety argument (no double-write, no gap):
// - Parts tile each segment's remaining range disjointly. A split
//   atomically (under `lock`) shrinks the victim part's `end` to
//   the split point and creates a new part `[split, oldEnd)`.
// - A delegate writes a data chunk only while holding the
//   coordinator lock (`beginWrite`/`endWrite`), truncating the
//   chunk at the part's current `end`. A split therefore either
//   happens entirely before a chunk is written (the chunk is
//   truncated at the split point) or entirely after it (the split
//   point is computed from the already-updated cursor, at least
//   `minStealBytes` ahead of it). Two workers can never write the
//   same offset, and every offset belongs to exactly one part.
// - The victim's HTTP request still asks for its pre-split range;
//   the response is validated against that request exactly as
//   before (206, exact Content-Range, ETag), and bytes past the
//   split point in the final chunk are discarded, never written.
//   The thief issues its own validated Range + If-Range request
//   for the tail. Bytes from different representations are still
//   never combined: every part request carries the same If-Range
//   validator and the same response validation as a segment.
//
// Persistence (resumable engine): recorded progress for a stored
// segment is the *contiguous flushed prefix* only. Tail bytes
// written beyond a gap are not recorded; if the run pauses or
// crashes, resume re-fetches from the recorded prefix and
// overwrites them at the same offsets after revalidation —
// conservative and truthful, exactly the Phase 5 invariant.
// `claimPersist` hands out each recorded value at most once and
// monotonically, so two delegates of one segment can never flip
// the stored state backwards.

/// One claimable piece of a segment within a run: initially the
/// segment's whole remaining range, later possibly a stolen tail.
struct SegmentWorkItem: Sendable, Equatable {
    /// Stored segment this part belongs to.
    let segmentIndex: Int
    /// Coordinator-unique part identity.
    let partID: Int
    /// First byte offset of the part (inclusive). Attempts resume
    /// from a cursor at or after this offset.
    let start: Int64
    /// End byte offset (exclusive) at claim time. May shrink
    /// mid-attempt if this part is itself stolen from; always ask
    /// the coordinator for the current effective end.
    let end: Int64
}

/// Coordinates part claiming, stealing, write cursors, and
/// contiguous-prefix persistence accounting for one segmented run.
///
/// `@unchecked Sendable` justification: all mutable state is
/// guarded by `lock`. The one deliberate exception is the
/// `beginWrite`/`endWrite` pair, which holds `lock` across a
/// delegate's file write so a split cannot interleave with a
/// chunk write (see the safety argument above); callers must pair
/// them on every path and must not call coordinator methods in
/// between (NSLock is not reentrant).
final class WorkStealingCoordinator: @unchecked Sendable {
    /// Input description of one stored segment.
    struct SegmentInput: Sendable {
        let index: Int
        let start: Int64
        let end: Int64
        /// Bytes already recorded complete before this run
        /// (0 for a fresh plan). Parts tile
        /// `[start + initialCompleted, end)`.
        let initialCompleted: Int64
    }

    private struct Part {
        let id: Int
        let segmentIndex: Int
        let start: Int64
        var end: Int64
        /// Absolute offset up to which bytes are written.
        var cursor: Int64
        /// Absolute offset up to which bytes are written *and*
        /// flushed (synchronized) by the owning delegate.
        var flushedCursor: Int64
        var claimed: Bool
        var done: Bool
    }

    private struct SegmentState {
        let start: Int64
        let end: Int64
        let initialCompleted: Int64
        /// Highest contiguous completed value already handed to
        /// the store via `claimPersist`.
        var lastPersistedContiguous: Int64
    }

    private let lock = NSLock()
    private var parts: [Int: Part] = [:]
    private var segments: [Int: SegmentState] = [:]
    private var nextPartID = 0

    init(segments inputs: [SegmentInput]) {
        for input in inputs {
            segments[input.index] = SegmentState(
                start: input.start,
                end: input.end,
                initialCompleted: input.initialCompleted,
                lastPersistedContiguous: input.initialCompleted
            )
            let resumeOffset = input.start + input.initialCompleted
            if resumeOffset < input.end {
                let id = nextPartID
                nextPartID += 1
                parts[id] = Part(
                    id: id,
                    segmentIndex: input.index,
                    start: resumeOffset,
                    end: input.end,
                    cursor: resumeOffset,
                    flushedCursor: resumeOffset,
                    claimed: false,
                    done: false
                )
            }
        }
    }

    /// Whether every part of every segment is done. A segment
    /// that was already complete before the run has no parts and
    /// counts as done.
    var allComplete: Bool {
        lock.lock()
        defer { lock.unlock() }
        return parts.values.allSatisfy { $0.done }
    }

    /// Claims the next unclaimed initial part, if any. Workers
    /// call this first; only when no initial part remains do they
    /// steal, so the no-steal case issues exactly the same
    /// requests as the static Phase 4/5 plan.
    func claimInitial() -> SegmentWorkItem? {
        lock.lock()
        defer { lock.unlock() }
        // Deterministic order: lowest segment index, then offset.
        let candidate = parts.values
            .filter { !$0.claimed && !$0.done }
            .min { ($0.segmentIndex, $0.start) < ($1.segmentIndex, $1.start) }
        guard let candidate else { return nil }
        parts[candidate.id]?.claimed = true
        return SegmentWorkItem(
            segmentIndex: candidate.segmentIndex,
            partID: candidate.id,
            start: candidate.start,
            end: candidate.end
        )
    }

    /// Steals the tail half of the largest claimed-but-unfinished
    /// remainder, when that remainder is at least
    /// `2 * minStealBytes` (so both halves are worth a request).
    /// Returns nil when nothing is worth stealing; because
    /// remainders only shrink, a worker that gets nil here can
    /// safely exit — nothing will become stealable later.
    func trySteal(minStealBytes: Int64) -> SegmentWorkItem? {
        lock.lock()
        defer { lock.unlock() }
        let candidates = parts.values
            .filter { $0.claimed && !$0.done }
            .map { (index: $0.id, remaining: $0.end - $0.cursor) }
        guard let victimID = StealPlanner.victimPartID(
            candidates: candidates, minStealBytes: minStealBytes
        ), var victim = parts[victimID],
            let split = StealPlanner.splitPoint(
                cursor: victim.cursor,
                end: victim.end,
                minStealBytes: minStealBytes
            )
        else { return nil }

        let tailID = nextPartID
        nextPartID += 1
        let tail = Part(
            id: tailID,
            segmentIndex: victim.segmentIndex,
            start: split,
            end: victim.end,
            cursor: split,
            flushedCursor: split,
            claimed: true,
            done: false
        )
        victim.end = split
        parts[victimID] = victim
        parts[tailID] = tail
        return SegmentWorkItem(
            segmentIndex: tail.segmentIndex,
            partID: tailID,
            start: tail.start,
            end: tail.end
        )
    }

    /// The part's current end, after any steal shrank it.
    func effectiveEnd(partID: Int) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return parts[partID]?.end ?? 0
    }

    /// Begins a chunk write: acquires the coordinator lock and
    /// returns the part's current effective end. The caller must
    /// truncate the chunk at that end, write it, then call
    /// `endWrite` with the new cursor — on every path.
    func beginWrite(partID: Int) -> Int64 {
        lock.lock()
        return parts[partID]?.end ?? 0
    }

    /// Ends a chunk write begun with `beginWrite`, recording the
    /// written cursor and releasing the lock.
    func endWrite(partID: Int, cursor: Int64) {
        if var part = parts[partID] {
            part.cursor = max(part.cursor, cursor)
            parts[partID] = part
        }
        lock.unlock()
    }

    /// Records that bytes up to `cursor` are written and flushed.
    /// Only flushed bytes may ever be recorded as progress.
    func reportFlushed(partID: Int, cursor: Int64) {
        lock.lock()
        defer { lock.unlock() }
        if var part = parts[partID] {
            part.flushedCursor = max(part.flushedCursor, cursor)
            parts[partID] = part
        }
    }

    /// Marks a part fully written (its cursor reached its
    /// effective end).
    func markDone(partID: Int) {
        lock.lock()
        defer { lock.unlock() }
        if var part = parts[partID] {
            part.done = true
            part.cursor = max(part.cursor, part.end)
            parts[partID] = part
        }
    }

    /// Total bytes written for a segment in this run plus the
    /// prefix recorded before it. Parts are disjoint, so this
    /// never double-counts and never exceeds the segment length.
    /// Used for live progress (recorded progress is the stricter
    /// contiguous flushed prefix from `claimPersist`).
    func totalWritten(segmentIndex: Int) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        guard let segment = segments[segmentIndex] else { return 0 }
        let written = parts.values
            .filter { $0.segmentIndex == segmentIndex }
            .reduce(Int64(0)) { $0 + ($1.cursor - $1.start) }
        return segment.initialCompleted + written
    }

    /// The next contiguous flushed prefix worth recording for a
    /// segment, or nil when recorded progress would not advance.
    /// Each value is handed out at most once and values are
    /// monotonic, so concurrent delegates of one segment cannot
    /// regress the store or flip a completed segment back to
    /// pending. `isComplete` is true only when the contiguous
    /// prefix covers the whole segment.
    func claimPersist(
        segmentIndex: Int
    ) -> (completedBytes: Int64, isComplete: Bool)? {
        lock.lock()
        defer { lock.unlock() }
        guard var segment = segments[segmentIndex] else { return nil }
        // Walk parts in offset order from the resume offset,
        // extending the prefix while flushed bytes are contiguous.
        var contiguous = segment.start + segment.initialCompleted
        let ordered = parts.values
            .filter { $0.segmentIndex == segmentIndex }
            .sorted { $0.start < $1.start }
        for part in ordered {
            guard part.start <= contiguous else { break }
            contiguous = max(contiguous, min(part.flushedCursor, part.end))
        }
        let completed = contiguous - segment.start
        guard completed > segment.lastPersistedContiguous else {
            return nil
        }
        segment.lastPersistedContiguous = completed
        segments[segmentIndex] = segment
        return (
            completedBytes: completed,
            isComplete: completed >= segment.end - segment.start
        )
    }
}
