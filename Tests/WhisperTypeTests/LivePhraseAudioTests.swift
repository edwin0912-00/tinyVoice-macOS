import AVFoundation
import XCTest
@testable import AEDWhisper

final class LivePhraseAudioTests: XCTestCase {
    private func samples(in url: URL) throws -> [Int16] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        let expectedCount = Int(file.length)
        let capacity: AVAudioFrameCount = 65_536
        var result: [Int16] = []
        result.reserveCapacity(expectedCount)
        while file.framePosition < file.length {
            let frameCapacity = min(capacity, AVAudioFrameCount(file.length - file.framePosition))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                        frameCapacity: frameCapacity))
            try file.read(into: buffer, frameCount: frameCapacity)
            let channel = try XCTUnwrap(buffer.int16ChannelData)
            result.append(contentsOf: UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength)))
        }
        XCTAssertEqual(result.count, expectedCount)
        return result
    }

    private func assertPrivate(_ url: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600, file: file, line: line)
    }

    private func byteCount(at url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap((attributes[.size] as? NSNumber)?.intValue)
    }

    func testSpilledPhrasePreservesEverySampleInOrderWithBoundedMemory() throws {
        let audio = LivePhraseAudio(memoryLimit: 1024)
        let expected = (0..<20_001).map { Int16($0 % 16_000) }
        for offset in stride(from: 0, to: expected.count, by: 333) {
            try audio.append(Array(expected[offset..<min(offset + 333, expected.count)]))
            XCTAssertLessThan(audio.bufferedSampleCount, 1024)
        }
        let url = try audio.finish()
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        XCTAssertEqual(file.length, AVAudioFramePosition(expected.count))
        XCTAssertEqual(try samples(in: url), expected)
    }

    func testSnapshotsStayExactAcrossAppendAndFinishWithPrivateOwnership() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-phrase-snapshot-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var audio: LivePhraseAudio? = LivePhraseAudio(memoryLimit: 16_000, directory: directory)
        let prefix = (0..<400_000).map { Int16(($0 % 32_000) - 16_000) } // 25 seconds at 16 kHz.
        for offset in stride(from: 0, to: prefix.count, by: 8_000) {
            try audio?.append(Array(prefix[offset..<min(offset + 8_000, prefix.count)]))
            XCTAssertLessThan(audio?.bufferedSampleCount ?? 0, 16_000)
        }

        let spillURL = try XCTUnwrap(audio?.scratchURL)
        try assertPrivate(spillURL)

        let start = ProcessInfo.processInfo.systemUptime
        let firstSnapshot = try XCTUnwrap(try audio?.snapshot())
        let snapshotSeconds = ProcessInfo.processInfo.systemUptime - start
        print(String(format: "25-second LivePhraseAudio snapshot: %.3f seconds", snapshotSeconds))
        let secondSnapshot = try XCTUnwrap(try audio?.snapshot())
        XCTAssertNotEqual(firstSnapshot, secondSnapshot, "each snapshot needs its own finalized WAV")
        try assertPrivate(firstSnapshot)
        try assertPrivate(secondSnapshot)
        XCTAssertEqual(try samples(in: firstSnapshot), prefix)
        XCTAssertEqual(try samples(in: secondSnapshot), prefix)

        let suffix = (0..<12_345).map { Int16(20_000 - ($0 % 25_000)) }
        try audio?.append(suffix)
        let finishedURL = try XCTUnwrap(try audio?.finish())
        try assertPrivate(finishedURL)
        XCTAssertEqual(try samples(in: finishedURL), prefix + suffix)
        XCTAssertEqual(try samples(in: firstSnapshot), prefix,
                       "later appends and finish must not mutate an earlier snapshot")

        audio = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: spillURL.path), "instance-owned raw scratch is cleaned up")
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstSnapshot.path), "snapshots belong to their callers")
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondSnapshot.path), "later snapshots stay independent")
        XCTAssertTrue(FileManager.default.fileExists(atPath: finishedURL.path), "finish transfers the WAV to its caller")
        XCTAssertEqual(try samples(in: firstSnapshot), prefix)
        XCTAssertEqual(try samples(in: secondSnapshot), prefix)
        for url in [firstSnapshot, secondSnapshot, finishedURL] {
            try FileManager.default.removeItem(at: url)
        }
    }

    func testConsumePrefixSnapshotsRemainingAudioAndKeepsAppendsOrdered() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-phrase-consume-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var audio: LivePhraseAudio? = LivePhraseAudio(memoryLimit: 4, directory: directory)
        let firstPhrase = [Int16(101), 102, 103, 104, 105, 106]
        let secondPhrase = [Int16(201), 202, 203, 204, 205, 206, 207, 208]
        let laterSpeech = [Int16(301), 302, 303, 304, 305]
        let afterEmpty = [Int16(401), 402, 403]

        try audio!.append(firstPhrase + secondPhrase)
        let firstSnapshot = try audio!.snapshot()
        let spillURL = try XCTUnwrap(audio?.scratchURL)
        XCTAssertEqual(try samples(in: firstSnapshot), firstPhrase + secondPhrase)
        try assertPrivate(spillURL)
        try assertPrivate(firstSnapshot)

        let originalCount = audio!.sampleCount
        XCTAssertThrowsError(try audio!.consumePrefix(sampleCount: -1)) {
            XCTAssertTrue($0 is LivePhraseAudioError)
        }
        XCTAssertThrowsError(try audio!.consumePrefix(sampleCount: originalCount + 1)) {
            XCTAssertTrue($0 is LivePhraseAudioError)
        }
        try audio!.consumePrefix(sampleCount: 0)
        XCTAssertEqual(audio!.sampleCount, originalCount, "invalid and empty consumes leave the phrase untouched")
        let afterRejectedConsume = try audio!.snapshot()
        XCTAssertEqual(try samples(in: afterRejectedConsume), firstPhrase + secondPhrase)

        try audio!.consumePrefix(sampleCount: firstPhrase.count)
        XCTAssertEqual(audio!.sampleCount, secondPhrase.count)
        let remainingSnapshot = try audio!.snapshot()
        XCTAssertEqual(try samples(in: remainingSnapshot), secondPhrase)
        try assertPrivate(remainingSnapshot)

        try audio!.append(laterSpeech)
        XCTAssertEqual(audio!.sampleCount, secondPhrase.count + laterSpeech.count)
        let withLaterSpeech = try audio!.snapshot()
        XCTAssertEqual(try samples(in: withLaterSpeech), secondPhrase + laterSpeech)
        XCTAssertEqual(try samples(in: firstSnapshot), firstPhrase + secondPhrase,
                       "consumption and appends must not mutate an earlier snapshot")
        XCTAssertEqual(try samples(in: remainingSnapshot), secondPhrase,
                       "later appends must not mutate the remaining-prefix snapshot")

        try audio!.consumePrefix(sampleCount: audio!.sampleCount)
        XCTAssertEqual(audio!.sampleCount, 0)
        XCTAssertThrowsError(try audio!.snapshot(), "an empty logical phrase has no snapshot")
        try audio!.append(afterEmpty)
        XCTAssertEqual(audio!.sampleCount, afterEmpty.count)
        let finishedURL = try audio!.finish()
        XCTAssertEqual(try samples(in: finishedURL), afterEmpty,
                       "appending after consuming everything starts the new logical phrase at its first sample")
        try assertPrivate(finishedURL)

        audio = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: spillURL.path), "instance-owned raw scratch is cleaned up")
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstSnapshot.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: remainingSnapshot.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: withLaterSpeech.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: finishedURL.path), "finish transfers WAV ownership to the caller")
        XCTAssertEqual(try samples(in: firstSnapshot), firstPhrase + secondPhrase)
        XCTAssertEqual(try samples(in: remainingSnapshot), secondPhrase)
        XCTAssertEqual(try samples(in: withLaterSpeech), secondPhrase + laterSpeech)
        for url in [firstSnapshot, remainingSnapshot, withLaterSpeech, finishedURL] {
            try FileManager.default.removeItem(at: url)
        }
    }

    func testRepeatedPrefixConsumesCompactPhysicalSpillAndPreserveSnapshots() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-phrase-compaction-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var audio: LivePhraseAudio? = LivePhraseAudio(memoryLimit: 1024, directory: directory)
        let phraseA = (0..<20_001).map { Int16(($0 % 30_000) - 15_000) }
        let phraseB = (0..<30_003).map { Int16(15_000 - ($0 % 30_000)) }
        let phraseC = (0..<12_345).map { Int16(($0 % 24_000) - 12_000) }

        try audio!.append(phraseA + phraseB)
        let snapshotAB = try audio!.snapshot()
        let spillAB = try XCTUnwrap(audio?.scratchURL)
        XCTAssertEqual(try byteCount(at: spillAB), (phraseA.count + phraseB.count) * MemoryLayout<Int16>.stride)
        try assertPrivate(spillAB)
        XCTAssertEqual(try samples(in: snapshotAB), phraseA + phraseB)

        try audio!.consumePrefix(sampleCount: phraseA.count)
        let spillB = try XCTUnwrap(audio?.scratchURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: spillAB.path), "the consumed spill is retired")
        XCTAssertEqual(try byteCount(at: spillB), phraseB.count * MemoryLayout<Int16>.stride)
        XCTAssertEqual(audio?.sampleCount, phraseB.count)
        try assertPrivate(spillB)
        let snapshotB = try audio!.snapshot()
        XCTAssertEqual(try samples(in: snapshotB), phraseB)

        try audio!.append(phraseC)
        let snapshotBC = try audio!.snapshot()
        XCTAssertEqual(try byteCount(at: try XCTUnwrap(audio?.scratchURL)),
                       (phraseB.count + phraseC.count) * MemoryLayout<Int16>.stride)
        XCTAssertEqual(try samples(in: snapshotBC), phraseB + phraseC)

        try audio!.consumePrefix(sampleCount: phraseB.count)
        let spillC = try XCTUnwrap(audio?.scratchURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: spillB.path), "the second consumed spill is retired")
        XCTAssertEqual(try byteCount(at: spillC), phraseC.count * MemoryLayout<Int16>.stride)
        XCTAssertEqual(audio?.sampleCount, phraseC.count)
        try assertPrivate(spillC)
        let snapshotC = try audio!.snapshot()
        XCTAssertEqual(try samples(in: snapshotC), phraseC)

        XCTAssertEqual(try samples(in: snapshotAB), phraseA + phraseB)
        XCTAssertEqual(try samples(in: snapshotB), phraseB)
        XCTAssertEqual(try samples(in: snapshotBC), phraseB + phraseC)
        XCTAssertEqual(try samples(in: snapshotC), phraseC)

        try audio!.consumePrefix(sampleCount: phraseC.count)
        XCTAssertEqual(audio?.sampleCount, 0)
        XCTAssertNil(audio?.scratchURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: spillC.path))

        audio = nil
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshotAB.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshotB.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshotBC.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshotC.path))
        for url in [snapshotAB, snapshotB, snapshotBC, snapshotC] {
            try FileManager.default.removeItem(at: url)
        }
    }

    func testCompactionCopyFailureLeavesOldLogicalPhraseIntact() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-phrase-copy-failure-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var audio: LivePhraseAudio? = LivePhraseAudio(memoryLimit: 4, directory: directory)
        let phrase = (0..<16).map { Int16(($0 * 509) - 4_000) }
        try audio!.append(phrase)
        let spillURL = try XCTUnwrap(audio?.scratchURL)
        let movedURL = directory.appendingPathComponent("preserved-original.pcm")
        try FileManager.default.moveItem(at: spillURL, to: movedURL)
        try FileManager.default.createDirectory(at: spillURL, withIntermediateDirectories: false)

        XCTAssertThrowsError(try audio!.consumePrefix(sampleCount: 3), "reading the old spill path as a directory fails compaction")
        XCTAssertEqual(audio?.sampleCount, phrase.count)
        XCTAssertEqual(audio?.scratchURL, spillURL)

        try FileManager.default.removeItem(at: spillURL)
        try FileManager.default.moveItem(at: movedURL, to: spillURL)
        let snapshot = try audio!.snapshot()
        XCTAssertEqual(try samples(in: snapshot), phrase,
                       "a failed copy must leave the original phrase available for a later snapshot")

        audio = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: spillURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshot.path))
        try FileManager.default.removeItem(at: snapshot)
    }

    func testDiscardingUnfinishedPhraseDeletesItsSpillFile() throws {
        var audio: LivePhraseAudio? = LivePhraseAudio(memoryLimit: 1024)
        try audio?.append([Int16](repeating: 42, count: 2048))
        let url = try XCTUnwrap(audio?.scratchURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        audio = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}
