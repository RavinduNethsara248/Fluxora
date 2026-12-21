import Foundation
import CryptoKit

/// Deterministic fixture byte generation.
///
/// A fixture is identified by `(seed, version)` and has a logical size
/// that may exceed physical memory (offsets past 4 GB are first-class).
/// Byte `i` is derived from a splitmix64-based stream; the derivation
/// is O(1) per byte, so no multi-gigabyte allocation is ever needed
/// and independently generated segments match the corresponding slice
/// of the whole.
///
/// Known-answer properties (independently verified before encoding,
/// asserted in FluxoraHTTPFixtureTests):
/// - Same (seed, version, offset, length) always yields identical bytes.
/// - Different versions (or seeds) yield different bytes, enabling
///   representation-change fixtures.
/// - The stream is pseudorandom, not a short repeating pattern, so
///   mispositioned segments are detectable.
///
/// The formula in `byte(at:seed:version:)` is FROZEN. Changing any
/// constant or the ordering invalidates every known-answer vector and
/// every recorded fixture checksum in the project. If a vector test
/// fails, the code has drifted from this formula; fix the code, do
/// not regenerate the vectors.
public enum FixtureGenerator {
    public static let maxLogicalSize: Int64 = Int64.max

    /// One byte of fixture content at a logical index.
    public static func byte(at index: Int64, seed: UInt64, version: Int) -> UInt8 {
        precondition(index >= 0, "fixture index must be non-negative")
        let c: UInt64 = 0x9E3779B97F4A7C15
        let m: UInt64 = 0x85EBCA6B2F0C4805
        let idx = UInt64(bitPattern: index)
        let base = seed &+ (UInt64(bitPattern: Int64(version)) &* c)
        var z = splitmix64Step(base &+ idx &+ c)
        z ^= (idx &* m)
        z = splitmix64Step(z)
        return UInt8(truncatingIfNeeded: z)
    }

    /// A contiguous chunk of `count` bytes starting at `offset`.
    /// Bounded memory: at most `count` bytes are materialized.
    public static func chunk(offset: Int64, count: Int, seed: UInt64, version: Int) -> Data {
        precondition(offset >= 0, "fixture offset must be non-negative")
        precondition(count >= 0, "chunk length must be non-negative")
        var bytes: [UInt8] = []
        bytes.reserveCapacity(count)
        for i in 0..<count {
            bytes.append(byte(at: offset + Int64(i), seed: seed, version: version))
        }
        return Data(bytes)
    }

    /// One splitmix64 step.
    private static func splitmix64Step(_ x: UInt64) -> UInt64 {
        let m1: UInt64 = 0xBF58476D1CE4E5B9
        let m2: UInt64 = 0x94D049BB133111EB
        var z = x &+ 0x9E3779B97F4A7C15
        z = ((z ^ (z >> 30)) &* m1) & 0xFFFFFFFFFFFFFFFF
        z = ((z ^ (z >> 27)) &* m2) & 0xFFFFFFFFFFFFFFFF
        return z ^ (z >> 31)
    }
}

/// A concrete fixture descriptor with its content identity.
public struct FixtureDescriptor: Sendable, Hashable {
    public let seed: UInt64
    public let version: Int
    public let size: Int64
    /// Expected SHA-256 of the full content (hex, lowercase) where a
    /// known-answer value is supplied, so integrity checks are not
    /// computed by the implementation under test.
    public let expectedSHA256: String?

    public init(seed: UInt64, version: Int = 1, size: Int64, expectedSHA256: String? = nil) {
        precondition(size >= 0, "fixture size must be non-negative")
        self.seed = seed
        self.version = version
        self.size = size
        self.expectedSHA256 = expectedSHA256
    }

    /// A chunk of this fixture's content. Out-of-range reads yield
    /// empty data (documented semantics for range-request handling);
    /// reads that run past the end are clamped to the fixture size.
    public func chunk(offset: Int64, count: Int) -> Data {
        guard offset >= 0, offset < size, count > 0 else { return Data() }
        let clamped = Int(min(Int64(count), size - offset))
        return FixtureGenerator.chunk(offset: offset, count: clamped, seed: seed, version: version)
    }

    /// SHA-256 of the whole fixture, computed in bounded 16 KiB
    /// windows. Never allocates `size` bytes. Only call this for
    /// fixtures of practical size; a multi-gigabyte logical fixture
    /// would take proportionally long to hash.
    public func sha256() -> String {
        let hasher = SHA256Streaming()
        var offset: Int64 = 0
        let chunkSize = 16 * 1024
        while offset < size {
            let n = Int(min(Int64(chunkSize), size - offset))
            hasher.update(FixtureGenerator.chunk(offset: offset, count: n, seed: seed, version: version))
            offset += Int64(n)
        }
        return hasher.hexDigest()
    }
}

/// Streaming SHA-256 over bounded chunks, backed by CryptoKit (the
/// toolchain-verified module name; see Docs/TOOLCHAIN_VERIFY.md).
///
/// `@unchecked Sendable` justification: all access to the underlying
/// hasher is serialized through `lock`.
public final class SHA256Streaming: @unchecked Sendable {
    private var hasher = SHA256()
    private let lock = NSLock()

    public init() {}

    public func update(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        hasher.update(data: data)
    }

    public func hexDigest() -> String {
        lock.lock()
        defer { lock.unlock() }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
