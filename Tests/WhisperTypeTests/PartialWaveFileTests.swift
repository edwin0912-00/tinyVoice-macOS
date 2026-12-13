import XCTest
@testable import AEDWhisper

final class PartialWaveFileTests: XCTestCase {

    /// A recorder-shaped file: a reserved header far larger than 44 bytes, and
    /// both length fields still zero because the take has not stopped.
    private func partialRecording(payloadBytes: Int, reservedHeader: Int = 4096) -> Data {
        var data = Data()
        data.append(contentsOf: Array("RIFF".utf8))
        data.append(contentsOf: [0, 0, 0, 0])
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        let fmtSize = UInt32(reservedHeader - 36)
        data.append(contentsOf: withUnsafeBytes(of: fmtSize.littleEndian, Array.init))
        data.append(Data(repeating: 0, count: Int(fmtSize)))
        data.append(contentsOf: Array("data".utf8))
        data.append(contentsOf: [0, 0, 0, 0])
        data.append(Data(repeating: 7, count: payloadBytes))
        return data
    }

    func testFindsTheDataChunkPastAReservedHeader() {
        let data = partialRecording(payloadBytes: 1000)
        // 12 bytes of RIFF/WAVE, then the fmt chunk header and its body.
        let expected = 12 + 8 + (4096 - 36)
        XCTAssertEqual(PartialWaveFile.dataChunkOffset(in: data), expected)
    }

    func testFillsInBothLengthFields() throws {
        let data = partialRecording(payloadBytes: 1000)
        let repaired = try XCTUnwrap(PartialWaveFile.repaired(data))
        XCTAssertEqual(repaired.count, data.count)

        func uint32(at offset: Int) -> UInt32 {
            repaired.subdata(in: offset..<(offset + 4)).withUnsafeBytes {
                $0.loadUnaligned(as: UInt32.self).littleEndian
            }
        }
        XCTAssertEqual(uint32(at: 4), UInt32(data.count - 8))
        let dataChunk = try XCTUnwrap(PartialWaveFile.dataChunkOffset(in: repaired))
        XCTAssertEqual(uint32(at: dataChunk + 4), 1000)
        // The audio itself must be untouched.
        XCTAssertEqual(repaired.suffix(1000), data.suffix(1000))
    }

    func testRefusesAnythingThatIsNotAWaveFileYet() {
        XCTAssertNil(PartialWaveFile.repaired(Data(repeating: 0, count: 64)))
        XCTAssertNil(PartialWaveFile.repaired(partialRecording(payloadBytes: 0)))
        XCTAssertNil(PartialWaveFile.repaired(Data("RIFFxxxxWAVE".utf8)))
    }
}
