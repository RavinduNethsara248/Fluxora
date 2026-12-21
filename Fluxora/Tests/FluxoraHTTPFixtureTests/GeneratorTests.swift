import FluxoraHTTPFixtureSupport
import Foundation
import Testing

@Suite("FixtureGenerator known answers")
struct GeneratorTests {

    @Test func knownAnswer64BytesSeed42Version1() {
        let descriptor = FixtureDescriptor(seed: 42, version: 1, size: 64)
        #expect(descriptor.sha256() == "da9539606b33021d74fb458e472e8c2fc7c38f998a34b74ccd03b7f0f96fb511")
        let chunk = FixtureGenerator.chunk(offset: 0, count: 64, seed: 42, version: 1)
        #expect(chunk.count == 64)
        #expect(sha256Hex(chunk) == "da9539606b33021d74fb458e472e8c2fc7c38f998a34b74ccd03b7f0f96fb511")
    }

    @Test func knownAnswer64BytesSeed42Version2() {
        let descriptor = FixtureDescriptor(seed: 42, version: 2, size: 64)
        #expect(descriptor.sha256() == "bcfafe2b5d369409f787d3f43a22f6ced5de53cdd1c37933b4a6720fa8bd5d43")
        let chunk = FixtureGenerator.chunk(offset: 0, count: 64, seed: 42, version: 2)
        #expect(sha256Hex(chunk) == "bcfafe2b5d369409f787d3f43a22f6ced5de53cdd1c37933b4a6720fa8bd5d43")
    }

    @Test func knownAnswer1024BytesSeed7Version3() {
        let descriptor = FixtureDescriptor(seed: 7, version: 3, size: 1024)
        #expect(descriptor.sha256() == "c65aab8f43b45a65bbfe2313388b8633febb7e0b57fa8dfab7a43c317836b710")
        let chunk = FixtureGenerator.chunk(offset: 0, count: 1024, seed: 7, version: 3)
        #expect(chunk.count == 1024)
        #expect(sha256Hex(chunk) == "c65aab8f43b45a65bbfe2313388b8633febb7e0b57fa8dfab7a43c317836b710")
    }

    @Test func knownAnswerFirstByteSeed42Version1() {
        #expect(FixtureGenerator.byte(at: 0, seed: 42, version: 1) == 0x4B)
    }

    @Test func knownAnswerBytesBeyond4GB() {
        let chunk = FixtureGenerator.chunk(offset: 5_000_000_000, count: 16, seed: 42, version: 1)
        #expect(chunk.count == 16)
        #expect(hexString(chunk) == "6d59b14792b523a63b249b61ef265680")
        // Each byte also matches the single-byte entry point at that offset.
        for i in 0..<16 {
            #expect(chunk[chunk.startIndex + i]
                == FixtureGenerator.byte(at: 5_000_000_000 + Int64(i), seed: 42, version: 1))
        }
    }

    @Test func segmentConsistencyChunkSlicesMatchWhole() {
        let whole = FixtureGenerator.chunk(offset: 0, count: 1024, seed: 42, version: 1)
        // Reassemble from uneven segments, including a 1-byte and empty segment.
        var reassembled = Data()
        reassembled.append(FixtureGenerator.chunk(offset: 0, count: 1, seed: 42, version: 1))
        reassembled.append(FixtureGenerator.chunk(offset: 1, count: 0, seed: 42, version: 1))
        reassembled.append(FixtureGenerator.chunk(offset: 1, count: 99, seed: 42, version: 1))
        reassembled.append(FixtureGenerator.chunk(offset: 100, count: 412, seed: 42, version: 1))
        reassembled.append(FixtureGenerator.chunk(offset: 512, count: 512, seed: 42, version: 1))
        #expect(reassembled == whole)

        // Interior slice equals the corresponding slice of the whole.
        let slice = FixtureGenerator.chunk(offset: 100, count: 200, seed: 42, version: 1)
        #expect(slice == Data(whole[100..<300]))

        // Descriptor chunks agree with the generator.
        let descriptor = FixtureDescriptor(seed: 42, version: 1, size: 1024)
        #expect(descriptor.chunk(offset: 0, count: 1024) == whole)
        #expect(descriptor.chunk(offset: 100, count: 200) == slice)
    }

    @Test func byteMatchesChunkAtEveryPosition() {
        let chunk = FixtureGenerator.chunk(offset: 0, count: 256, seed: 123, version: 2)
        for i in 0..<256 {
            #expect(chunk[chunk.startIndex + i]
                == FixtureGenerator.byte(at: Int64(i), seed: 123, version: 2))
        }
    }

    @Test func versionChangeChangesContent() {
        let v1 = FixtureGenerator.chunk(offset: 0, count: 64, seed: 42, version: 1)
        let v2 = FixtureGenerator.chunk(offset: 0, count: 64, seed: 42, version: 2)
        #expect(v1 != v2)
        #expect(sha256Hex(v1) != sha256Hex(v2))
        let d1 = FixtureDescriptor(seed: 42, version: 1, size: 64)
        let d2 = FixtureDescriptor(seed: 42, version: 2, size: 64)
        #expect(d1.sha256() != d2.sha256())
    }

    @Test func seedChangeChangesContent() {
        let a = FixtureGenerator.chunk(offset: 0, count: 64, seed: 42, version: 1)
        let b = FixtureGenerator.chunk(offset: 0, count: 64, seed: 43, version: 1)
        #expect(a != b)
        #expect(sha256Hex(a) != sha256Hex(b))
    }

    @Test func emptyDescriptorSHA256() {
        let descriptor = FixtureDescriptor(seed: 42, version: 1, size: 0)
        #expect(descriptor.sha256() == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(descriptor.chunk(offset: 0, count: 0).isEmpty)
        #expect(sha256Hex(Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    @Test func oneByteDescriptorSHA256() {
        // Single byte is 0x4B for seed 42, version 1 (known answer above).
        let descriptor = FixtureDescriptor(seed: 42, version: 1, size: 1)
        #expect(descriptor.chunk(offset: 0, count: 1) == Data([0x4B]))
        #expect(descriptor.sha256() == "86be9a55762d316a3026c2836d044f5fc76e34da10e1b45feee5f18be7edb177")
    }

    @Test func descriptorChunkClamping() {
        let descriptor = FixtureDescriptor(seed: 42, version: 1, size: 100)
        // Request running past the end is clamped to size.
        let tail = descriptor.chunk(offset: 90, count: 50)
        #expect(tail.count == 10)
        #expect(tail == FixtureGenerator.chunk(offset: 90, count: 10, seed: 42, version: 1))
        // Offset exactly at the end yields nothing.
        #expect(descriptor.chunk(offset: 100, count: 10).isEmpty)
        // Offset beyond the end yields nothing.
        #expect(descriptor.chunk(offset: 10_000, count: 10).isEmpty)
        // Whole-file request larger than size is clamped.
        #expect(descriptor.chunk(offset: 0, count: 10_000).count == 100)
        // Zero-count request inside the file is empty.
        #expect(descriptor.chunk(offset: 50, count: 0).isEmpty)
    }

    @Test func streamingHasherMatchesDescriptorAcrossUpdates() {
        let descriptor = FixtureDescriptor(seed: 7, version: 3, size: 1024)
        let hasher = SHA256Streaming()
        hasher.update(descriptor.chunk(offset: 0, count: 1))
        hasher.update(Data())
        hasher.update(descriptor.chunk(offset: 1, count: 511))
        hasher.update(descriptor.chunk(offset: 512, count: 512))
        #expect(hasher.hexDigest() == descriptor.sha256())
        #expect(hasher.hexDigest() == "c65aab8f43b45a65bbfe2313388b8633febb7e0b57fa8dfab7a43c317836b710")
    }
}
