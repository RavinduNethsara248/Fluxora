import Testing
import Foundation
@testable import FluxoraCore

@Test func newIDsAreUnique() {
    let a = DownloadID()
    let b = DownloadID()
    #expect(a != b)
}

@Test func stringRoundTripPreservesIdentity() {
    let id = DownloadID()
    let restored = DownloadID(rawString: id.description)
    #expect(restored == id)
    #expect(restored?.raw == id.raw)
}

@Test func malformedStringsReturnNil() {
    #expect(DownloadID(rawString: "garbage") == nil)
    #expect(DownloadID(rawString: "") == nil)
    #expect(DownloadID(rawString: "12345") == nil)
}

@Test func codableRoundTrip() throws {
    let id = DownloadID()
    let data = try JSONEncoder().encode(id)
    let restored = try JSONDecoder().decode(DownloadID.self, from: data)
    #expect(restored == id)
}
