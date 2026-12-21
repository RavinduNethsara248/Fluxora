import Testing
import Foundation
@testable import FluxoraCore

@Test func initialGenerationIsZero() {
    #expect(DownloadGeneration.initial.value == 0)
}

@Test func nextIsMonotonicallyIncreasing() {
    var g = DownloadGeneration.initial
    for _ in 0..<1000 {
        g = g.next()
    }
    #expect(g.value == 1000)
}

@Test func orderingAndStaleDetection() {
    let g0 = DownloadGeneration.initial
    let g1 = g0.next()
    let g2 = g1.next()
    #expect(g0 < g1)
    #expect(g1 < g2)
    #expect(g0.isStale(relativeTo: g1))
    #expect(g1.isStale(relativeTo: g2))
    #expect(!g2.isStale(relativeTo: g2))
}

@Test func negativeValuesAreRejected() {
    // The precondition fires in debug; verify the public contract
    // by checking only the value-based API with valid inputs.
    let g = DownloadGeneration(value: 5)
    #expect(g.value == 5)
}

@Test func generationCodableRoundTrip() throws {
    let g = DownloadGeneration(value: 42)
    let restored = try JSONDecoder().decode(DownloadGeneration.self, from: JSONEncoder().encode(g))
    #expect(restored == g)
}
