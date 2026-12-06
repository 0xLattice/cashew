import Testing
import Foundation
@testable import cashew

/// `DagCBORByteString` is a CBOR byte string on the wire; `Data` stays
/// base64 text, the layout existing CIDs depend on.
@Suite("DagCBOR byte strings")
struct DagCBORByteStringTests {
    struct Signed: Codable, Equatable {
        let bytes: DagCBORByteString
    }

    struct Legacy: Codable, Equatable {
        let bytes: Data
    }

    struct Listed: Codable, Equatable {
        let items: [DagCBORByteString]
    }

    static let payload = Data([0x00, 0xff, 0x10, 0x20])

    /// {"bytes": h'00ff1020'}
    static let asByteString = Data([0xa1, 0x65] + Array("bytes".utf8) + [0x44, 0x00, 0xff, 0x10, 0x20])

    @Test func aByteStringIsWrittenAsMajorTypeTwo() throws {
        let encoded = try DagCBOR.encode(Signed(bytes: DagCBORByteString(Self.payload)))
        #expect(encoded == Self.asByteString)
        #expect(try DagCBOR.decode(Signed.self, from: encoded) == Signed(bytes: DagCBORByteString(Self.payload)))
    }

    @Test func aByteStringCostsItsOwnLength() throws {
        let large = Data(repeating: 0xab, count: 7_856)
        let encoded = try DagCBOR.encode(Signed(bytes: DagCBORByteString(large)))
        // Map head, the key, a three-byte string head, the bytes.
        #expect(encoded.count == 1 + 6 + 3 + 7_856)
    }

    @Test func dataIsStillWrittenAsBase64Text() throws {
        let encoded = try DagCBOR.encode(Legacy(bytes: Self.payload))
        let text = Array(Self.payload.base64EncodedString().utf8)
        #expect(encoded == Data([0xa1, 0x65] + Array("bytes".utf8) + [0x60 | UInt8(text.count)] + text))
    }

    @Test func aByteStringIsNotReadFromText() throws {
        let asText = try DagCBOR.encode(Legacy(bytes: Self.payload))
        #expect(throws: (any Error).self) { try DagCBOR.decode(Signed.self, from: asText) }
    }

    @Test func dataWrittenAsAByteStringIsNotCanonical() throws {
        #expect(throws: (any Error).self) { try DagCBOR.decode(Legacy.self, from: Self.asByteString) }
    }

    @Test func byteStringsInAnArrayRoundTrip() throws {
        let value = Listed(items: [DagCBORByteString(Self.payload), DagCBORByteString(Data())])
        let encoded = try DagCBOR.encode(value)
        #expect(try DagCBOR.decode(Listed.self, from: encoded) == value)
        #expect(encoded.suffix(6) == Data([0x44, 0x00, 0xff, 0x10, 0x20, 0x40]))
    }

    @Test func jsonSeesTheDataInside() throws {
        let value = Signed(bytes: DagCBORByteString(Self.payload))
        let json = try JSONEncoder().encode(value)
        #expect(String(decoding: json, as: UTF8.self) == #"{"bytes":"AP8QIA=="}"#)
        #expect(try JSONDecoder().decode(Signed.self, from: json) == value)
    }
}
