import Foundation
import PDFKit
import CryptoKit
#if canImport(AppKit)
import AppKit
#endif

/// Turns a file on disk into text plus metadata (`extract`), then splits
/// that text into retrieval-sized pieces (`chunk`). Neither step touches
/// `KnowledgeStore` - this type only knows how to read bytes and produce
/// `DocumentChunk`s; `KnowledgeStore.ingest(document:chunks:)` is what
/// decides whether that is new, unchanged, or a replacement.
enum DocumentIngestError: Error, Equatable, CustomStringConvertible {
    /// The file extension (lowercased, without the dot) is not one of the
    /// formats this app reads. Named explicitly rather than silently
    /// treating the bytes as text - a binary read as UTF-8 usually "works"
    /// and produces garbage nobody notices until search returns it.
    case unsupportedExtension(String)
    /// The file could not be decoded by any path this format supports.
    case unreadable(String)

    var description: String {
        switch self {
        case .unsupportedExtension(let ext):
            return "unsupported file extension: .\(ext)"
        case .unreadable(let name):
            return "could not extract text from \(name)"
        }
    }
}

/// The result of `DocumentIngest.extract`: the text plus whatever metadata
/// that particular format could produce along the way.
struct ExtractedDocument: Equatable {
    let text: String
    /// PDF page count. `nil` for every other format.
    let pageCount: Int?
    /// Which extraction path actually produced the text, e.g.
    /// `"docx-nsattributedstring"` vs `"docx-manual-unzip"` - useful for a
    /// caller (and a test) that wants to know which of the two DOCX paths
    /// ran, since only one of them is exercised on most files.
    let extractionMethod: String
}

enum DocumentIngest {

    // MARK: - Supported formats

    static let supportedExtensions: Set<String> = ["md", "markdown", "txt", "csv", "pdf", "docx", "rtf"]

    // MARK: - Extraction

    static func extract(fileAt url: URL) throws -> ExtractedDocument {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "md", "markdown", "txt", "csv":
            return try extractPlainText(url: url)
        case "pdf":
            return try extractPDF(url: url)
        case "docx":
            return try extractDOCX(url: url)
        case "rtf":
            return try extractRTF(url: url)
        default:
            throw DocumentIngestError.unsupportedExtension(ext.isEmpty ? url.lastPathComponent : ext)
        }
    }

    /// UTF-8 first, Latin-1 as a fallback so a stray non-UTF-8 byte in a
    /// `.txt`/`.csv`/`.md` file refuses nothing rather than throwing.
    private static func extractPlainText(url: URL) throws -> ExtractedDocument {
        let data = try Data(contentsOf: url)
        if let text = String(data: data, encoding: .utf8) {
            return ExtractedDocument(text: text, pageCount: nil, extractionMethod: "utf8")
        }
        guard let text = String(data: data, encoding: .isoLatin1) else {
            throw DocumentIngestError.unreadable(url.lastPathComponent)
        }
        return ExtractedDocument(text: text, pageCount: nil, extractionMethod: "latin1-fallback")
    }

    private static func extractPDF(url: URL) throws -> ExtractedDocument {
        guard let document = PDFDocument(url: url) else {
            throw DocumentIngestError.unreadable(url.lastPathComponent)
        }
        let text = document.string ?? ""
        return ExtractedDocument(text: text, pageCount: document.pageCount, extractionMethod: "pdfkit")
    }

    /// A `.docx` is a zip with `word/document.xml` inside. `NSAttributedString`
    /// reads that straight through `.officeOpenXML` on most files; when it
    /// cannot (a malformed zip entry, a template AppKit's reader rejects),
    /// this falls back to unzipping `word/document.xml` with the `unzip`
    /// binary macOS ships and stripping the XML tags by hand. Either path
    /// is recorded in `extractionMethod` so a caller can tell which one ran.
    private static func extractDOCX(url: URL) throws -> ExtractedDocument {
        if let attributed = try? NSAttributedString(
            url: url,
            options: [.documentType: NSAttributedString.DocumentType.officeOpenXML],
            documentAttributes: nil
        ) {
            return ExtractedDocument(text: attributed.string, pageCount: nil, extractionMethod: "docx-nsattributedstring")
        }
        let text = try manualUnzipDOCX(url: url)
        return ExtractedDocument(text: text, pageCount: nil, extractionMethod: "docx-manual-unzip")
    }

    private static func manualUnzipDOCX(url: URL) throws -> String {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("docx-extract-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-o", url.path, "word/document.xml", "-d", tempDir.path]
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        do {
            try process.run()
        } catch {
            throw DocumentIngestError.unreadable(url.lastPathComponent)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw DocumentIngestError.unreadable(url.lastPathComponent)
        }

        let xmlURL = tempDir.appendingPathComponent("word/document.xml")
        guard let xmlData = try? Data(contentsOf: xmlURL),
              let xml = String(data: xmlData, encoding: .utf8) else {
            throw DocumentIngestError.unreadable(url.lastPathComponent)
        }
        return stripDocxXML(xml)
    }

    /// Strips `word/document.xml` down to its text: paragraph-end tags
    /// become newlines so chunking still has paragraph boundaries to split
    /// on, every other tag is dropped, and the handful of XML entities
    /// Word writes are decoded back to plain characters.
    static func stripDocxXML(_ xml: String) -> String {
        var working = xml.replacingOccurrences(of: "</w:p>", with: "\n\n")
        working = working.replacingOccurrences(of: "<w:tab/>", with: "\t")
        working = working.replacingOccurrences(of: "<w:br/>", with: "\n")

        var result = ""
        result.reserveCapacity(working.count)
        var insideTag = false
        for character in working {
            if character == "<" {
                insideTag = true
                continue
            }
            if character == ">" {
                insideTag = false
                continue
            }
            if !insideTag {
                result.append(character)
            }
        }

        return result
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func extractRTF(url: URL) throws -> ExtractedDocument {
        guard let attributed = try? NSAttributedString(
            url: url,
            options: [.documentType: NSAttributedString.DocumentType.rtf],
            documentAttributes: nil
        ) else {
            throw DocumentIngestError.unreadable(url.lastPathComponent)
        }
        return ExtractedDocument(text: attributed.string, pageCount: nil, extractionMethod: "rtf")
    }

    // MARK: - Checksums

    /// SHA-256 of the source bytes, hex-encoded. This is the checksum
    /// `KnowledgeDocument.checksum` stores - computed from the file as it
    /// sits on disk, before extraction touches it, so it detects a changed
    /// file even when the extracted text happens to come out identical.
    static func checksum(ofFileAt url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return checksum(ofData: data)
    }

    static func checksum(ofData data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Chunking

    /// Target window: aim for the middle of the 800-1200 character range
    /// the task asks for, never going under `minChunkSize` while paragraphs
    /// remain to pack in, and splitting a paragraph that alone exceeds
    /// `maxChunkSize` at a word boundary rather than letting one chunk run
    /// unbounded.
    static let minChunkSize = 800
    static let maxChunkSize = 1200
    /// How far a chunk's start is pulled back into the previous chunk's
    /// territory, snapped to the nearest word boundary at or before that
    /// point so the overlap never starts mid-word. Chosen to comfortably
    /// hold one sentence, which is the unit the task asks to keep findable
    /// from either neighbour.
    static let overlapCharacters = 100

    /// Splits `text` into `DocumentChunk`s on paragraph boundaries where
    /// possible, packing paragraphs into 800-1200 character windows, never
    /// cutting a word, and overlapping each chunk (after the first) roughly
    /// `overlapCharacters` back into the one before it. A document shorter
    /// than one window still produces exactly one chunk.
    ///
    /// Offsets are UTF-16 (`NSString`/`NSRange` units, as Foundation uses
    /// throughout), so `chunk.text` is always exactly
    /// `(text as NSString).substring(with: NSRange(location: chunk.startOffset, length: chunk.endOffset - chunk.startOffset))`.
    static func chunk(text: String, documentID: String) -> [DocumentChunk] {
        let ns = text as NSString
        guard ns.length > 0 else { return [] }

        let paragraphs = splitParagraphs(ns)
        let windows = packWindows(paragraphs, in: ns)
        let overlapped = applyOverlap(windows, in: ns)

        return overlapped.enumerated().map { ordinal, range in
            DocumentChunk(
                documentID: documentID,
                ordinal: ordinal,
                startOffset: range.location,
                endOffset: range.location + range.length,
                text: ns.substring(with: range)
            )
        }
    }

    /// Splits on one-or-more blank lines. A document with no blank line at
    /// all (a single block of text) comes back as one "paragraph" covering
    /// the whole thing, which `packWindows` then falls through to
    /// word-boundary splitting for if it is too long.
    private static func splitParagraphs(_ ns: NSString) -> [NSRange] {
        let fullRange = NSRange(location: 0, length: ns.length)
        guard let regex = try? NSRegularExpression(pattern: "\\n[ \\t]*\\n[ \\t\\n]*") else {
            return [fullRange]
        }
        var ranges: [NSRange] = []
        var cursor = 0
        regex.enumerateMatches(in: ns as String, range: fullRange) { match, _, _ in
            guard let match else { return }
            let paragraphLength = match.range.location - cursor
            if paragraphLength > 0 {
                ranges.append(NSRange(location: cursor, length: paragraphLength))
            }
            cursor = match.range.location + match.range.length
        }
        if cursor < fullRange.length {
            ranges.append(NSRange(location: cursor, length: fullRange.length - cursor))
        }
        return ranges
    }

    /// Packs paragraphs into non-overlapping windows of roughly
    /// `minChunkSize...maxChunkSize` characters. A paragraph longer than
    /// `maxChunkSize` on its own is split at word boundaries first.
    private static func packWindows(_ paragraphs: [NSRange], in ns: NSString) -> [NSRange] {
        var windows: [NSRange] = []
        var currentStart: Int?
        var currentEnd = 0

        func flush() {
            if let start = currentStart, currentEnd > start {
                windows.append(NSRange(location: start, length: currentEnd - start))
            }
            currentStart = nil
        }

        for paragraph in paragraphs {
            if paragraph.length > maxChunkSize {
                flush()
                windows.append(contentsOf: splitLongParagraph(paragraph, in: ns))
                continue
            }
            let paragraphEnd = paragraph.location + paragraph.length
            guard let start = currentStart else {
                currentStart = paragraph.location
                currentEnd = paragraphEnd
                continue
            }
            let prospectiveLength = paragraphEnd - start
            if currentEnd - start >= minChunkSize && prospectiveLength > maxChunkSize {
                flush()
                currentStart = paragraph.location
                currentEnd = paragraphEnd
            } else {
                currentEnd = paragraphEnd
            }
        }
        flush()

        if windows.isEmpty {
            windows = [NSRange(location: 0, length: ns.length)]
        }
        return windows
    }

    /// Cuts one over-long paragraph into `<= maxChunkSize` pieces, always
    /// at a whitespace boundary - scanning backward from the ideal cut
    /// point to the nearest run of whitespace so no piece ends mid-word.
    /// Falls back to a hard cut only if a single "word" alone exceeds
    /// `maxChunkSize` (no whitespace to cut on at all), which no ordinary
    /// document hits.
    private static func splitLongParagraph(_ paragraph: NSRange, in ns: NSString) -> [NSRange] {
        var pieces: [NSRange] = []
        var cursor = paragraph.location
        let end = paragraph.location + paragraph.length

        while cursor < end {
            let idealEnd = min(cursor + maxChunkSize, end)
            var cutAt = idealEnd
            if idealEnd < end {
                var scan = idealEnd
                var foundBoundary = false
                while scan > cursor {
                    if isWhitespace(ns, at: scan - 1) {
                        cutAt = scan
                        foundBoundary = true
                        break
                    }
                    scan -= 1
                }
                if !foundBoundary {
                    cutAt = idealEnd
                }
            }
            if cutAt <= cursor { cutAt = idealEnd } // safety net against a zero-length piece
            pieces.append(NSRange(location: cursor, length: cutAt - cursor))
            cursor = cutAt
            while cursor < end && isWhitespace(ns, at: cursor) {
                cursor += 1
            }
        }
        return pieces
    }

    /// Extends every window but the first backward by up to
    /// `overlapCharacters`, snapped forward to the next word boundary so
    /// the overlap never starts mid-word. The window itself (its own end)
    /// is untouched - overlap comes entirely from the next chunk reaching
    /// back into the previous one's territory, so a sentence that falls
    /// inside that shared span reads whole from both sides.
    private static func applyOverlap(_ windows: [NSRange], in ns: NSString) -> [NSRange] {
        guard windows.count > 1 else { return windows }
        var result: [NSRange] = [windows[0]]
        for index in 1..<windows.count {
            let window = windows[index]
            let previousEnd = windows[index - 1].location + windows[index - 1].length
            let desiredStart = max(0, window.location - overlapCharacters)
            let snappedStart = min(snapForwardToWordBoundary(desiredStart, in: ns, upperBound: window.location), previousEnd)
            let newRange = NSRange(location: snappedStart, length: (window.location + window.length) - snappedStart)
            result.append(newRange)
        }
        return result
    }

    /// From `start`, scans forward for the first whitespace character and
    /// returns the offset right after it (the start of the next word) -
    /// never past `upperBound`. Used so overlap and long-paragraph splits
    /// both land on a real word boundary instead of cutting one in half.
    private static func snapForwardToWordBoundary(_ start: Int, in ns: NSString, upperBound: Int) -> Int {
        var index = start
        while index < upperBound {
            if isWhitespace(ns, at: index) {
                return min(index + 1, upperBound)
            }
            index += 1
        }
        return upperBound
    }

    private static func isWhitespace(_ ns: NSString, at index: Int) -> Bool {
        guard index >= 0, index < ns.length else { return false }
        let unichar = ns.character(at: index)
        guard let scalar = Unicode.Scalar(unichar) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }
}
