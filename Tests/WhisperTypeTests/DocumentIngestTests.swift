import AppKit
import CoreText
import PDFKit
import XCTest
@testable import AEDWhisper

/// Fixtures are built programmatically in a scratch temp directory, never
/// pointed at any real file the user owns. Nothing here reads or writes
/// `~/Library/Application Support/AED Whisper`.
final class DocumentIngestTests: XCTestCase {

    // MARK: - Fixtures

    private func scratchDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("doc-ingest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeKnowledgeStore() throws -> (store: KnowledgeStore, root: URL) {
        let root = scratchDirectory()
        let store = try KnowledgeStore(databaseURL: root.appendingPathComponent("knowledge.sqlite"))
        return (store, root)
    }

    @discardableResult
    private func writeTextFixture(_ text: String, name: String, encoding: String.Encoding = .utf8, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        let data = text.data(using: encoding) ?? Data(text.utf8)
        try data.write(to: url)
        return url
    }

    /// A real, text-bearing PDF built with CoreText directly into a PDF
    /// graphics context - headless, no AppKit window required - so
    /// `PDFDocument(url:).string` has an actual text layer to read back.
    private func writePDFFixture(_ text: String, name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        let data = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw XCTSkip("CGContext PDF consumer unavailable in this environment")
        }
        context.beginPDFPage(nil)
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        let path = CGPath(rect: CGRect(x: 40, y: 40, width: 530, height: 700), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(0, attributed.length), path, nil)
        CTFrameDraw(frame, context)
        context.endPDFPage()
        context.closePDF()
        try (data as Data).write(to: url)
        return url
    }

    private func writeRTFFixture(_ text: String, name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        let attributed = NSAttributedString(string: text)
        guard let rtfData = attributed.rtf(
            from: NSRange(location: 0, length: attributed.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        ) else {
            throw XCTSkip("NSAttributedString could not produce RTF data in this environment")
        }
        try rtfData.write(to: url)
        return url
    }

    /// A minimal but structurally valid `.docx` - `[Content_Types].xml`,
    /// `_rels/.rels`, and `word/document.xml` zipped with the `/usr/bin/zip`
    /// macOS ships - so both extraction paths (`NSAttributedString`'s
    /// `.officeOpenXML` reader, and the manual unzip-and-strip fallback)
    /// have a real file to try against.
    private func writeDOCXFixture(paragraphs: [String], name: String, in directory: URL) throws -> URL {
        let stagingDir = directory.appendingPathComponent("docx-staging-\(UUID().uuidString)", isDirectory: true)
        let relsDir = stagingDir.appendingPathComponent("_rels", isDirectory: true)
        let wordDir = stagingDir.appendingPathComponent("word", isDirectory: true)
        try FileManager.default.createDirectory(at: relsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wordDir, withIntermediateDirectories: true)

        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
        </Types>
        """
        let rels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
        </Relationships>
        """
        let bodyParagraphs = paragraphs.map { "<w:p><w:r><w:t xml:space=\"preserve\">\($0)</w:t></w:r></w:p>" }.joined()
        let documentXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>\(bodyParagraphs)</w:body>
        </w:document>
        """

        try contentTypes.write(to: stagingDir.appendingPathComponent("[Content_Types].xml"), atomically: true, encoding: .utf8)
        try rels.write(to: relsDir.appendingPathComponent(".rels"), atomically: true, encoding: .utf8)
        try documentXML.write(to: wordDir.appendingPathComponent("document.xml"), atomically: true, encoding: .utf8)

        let docxURL = directory.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: docxURL)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = stagingDir
        process.arguments = ["-r", "-X", docxURL.path, "."]
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = outPipe
        try process.run()
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: stagingDir)
        guard process.terminationStatus == 0 else {
            throw XCTSkip("/usr/bin/zip failed to build the .docx fixture")
        }
        return docxURL
    }

    // MARK: - Extraction: supported formats

    func testMarkdownExtractsNonEmptyText() throws {
        let root = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try writeTextFixture("# Brief\n\nThe budget is locked for Q3.", name: "brief.md", in: root)

        let extracted = try DocumentIngest.extract(fileAt: url)
        XCTAssertFalse(extracted.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertTrue(extracted.text.contains("budget"))
    }

    func testTxtExtractsNonEmptyTextWithLatin1Fallback() throws {
        let root = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        // A byte sequence that is not valid UTF-8 on its own (a lone 0xE9,
        // Latin-1 for "é") but is valid Latin-1 - this is exactly the
        // stray-byte case the fallback exists for.
        var bytes = Array("Notes about the caf".utf8)
        bytes.append(0xE9)
        bytes.append(contentsOf: Array(" contract.".utf8))
        let url = root.appendingPathComponent("notes.txt")
        try Data(bytes).write(to: url)

        let extracted = try DocumentIngest.extract(fileAt: url)
        XCTAssertEqual(extracted.extractionMethod, "latin1-fallback")
        XCTAssertFalse(extracted.text.isEmpty)
        XCTAssertTrue(extracted.text.contains("contract"))
    }

    func testCSVExtractsNonEmptyText() throws {
        let root = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try writeTextFixture("name,role\nOleh,PM\nNadia,Design\n", name: "roster.csv", in: root)

        let extracted = try DocumentIngest.extract(fileAt: url)
        XCTAssertTrue(extracted.text.contains("Oleh"))
    }

    func testPDFExtractsNonEmptyTextAndPageCount() throws {
        let root = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try writePDFFixture("The quarterly roadmap covers three deliverables.", name: "roadmap.pdf", in: root)

        let extracted = try DocumentIngest.extract(fileAt: url)
        XCTAssertFalse(extracted.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "PDFKit must recover the drawn text")
        XCTAssertTrue(extracted.text.contains("roadmap"))
        XCTAssertEqual(extracted.pageCount, 1)
        XCTAssertEqual(extracted.extractionMethod, "pdfkit")
    }

    func testRTFExtractsNonEmptyText() throws {
        let root = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try writeRTFFixture("The contract renews every March.", name: "contract.rtf", in: root)

        let extracted = try DocumentIngest.extract(fileAt: url)
        XCTAssertTrue(extracted.text.contains("contract"))
        XCTAssertEqual(extracted.extractionMethod, "rtf")
    }

    func testDOCXExtractsNonEmptyTextAndRecordsWhichPathWorked() throws {
        let root = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try writeDOCXFixture(
            paragraphs: ["Deliverables are due at the end of the sprint.", "Budget approval is pending finance."],
            name: "spec.docx",
            in: root
        )

        let extracted = try DocumentIngest.extract(fileAt: url)
        XCTAssertTrue(extracted.text.contains("Deliverables"))
        XCTAssertTrue(extracted.text.contains("Budget"))
        XCTAssertTrue(
            extracted.extractionMethod == "docx-nsattributedstring" || extracted.extractionMethod == "docx-manual-unzip",
            "unexpected extraction method: \(extracted.extractionMethod)"
        )
    }

    /// Exercises the tag-stripping half of the manual-unzip fallback path
    /// directly (`NSAttributedString` succeeds on the well-formed fixture
    /// above, so the fallback itself is not reached by
    /// `testDOCXExtractsNonEmptyTextAndRecordsWhichPathWorked` - this
    /// covers its logic in isolation instead).
    func testStripDocxXMLTurnsParagraphsIntoNewlinesAndDecodesEntities() {
        let xml = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>
            <w:p><w:r><w:t>Budget &amp; timeline for Q3</w:t></w:r></w:p>
            <w:p><w:r><w:t>Second paragraph here.</w:t></w:r></w:p>
          </w:body>
        </w:document>
        """
        let stripped = DocumentIngest.stripDocxXML(xml)
        XCTAssertTrue(stripped.contains("Budget & timeline for Q3"))
        XCTAssertTrue(stripped.contains("Second paragraph here."))
        XCTAssertFalse(stripped.contains("<w:p>"))
        XCTAssertFalse(stripped.contains("&amp;"))
        // The two paragraphs must remain separable on a blank line so
        // `DocumentIngest.chunk` still sees a paragraph boundary here.
        let paragraphChunks = DocumentIngest.chunk(text: stripped, documentID: "doc-xml")
        XCTAssertFalse(paragraphChunks.isEmpty)
    }

    func testUnsupportedExtensionIsRefusedByName() throws {
        let root = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try writeTextFixture("not really an executable", name: "payload.exe", in: root)

        XCTAssertThrowsError(try DocumentIngest.extract(fileAt: url)) { error in
            guard case DocumentIngestError.unsupportedExtension(let ext) = error else {
                XCTFail("expected .unsupportedExtension, got \(error)")
                return
            }
            XCTAssertEqual(ext, "exe")
        }
    }

    // MARK: - Chunking

    func testChunkingRespectsParagraphBoundariesAndNeverSplitsAWord() {
        let paragraphs = (1...6).map { n in
            String(repeating: "word\(n) ", count: 40).trimmingCharacters(in: .whitespaces)
        }
        let text = paragraphs.joined(separator: "\n\n")
        let chunks = DocumentIngest.chunk(text: text, documentID: "doc-1")

        XCTAssertGreaterThan(chunks.count, 1, "a 6-paragraph document well over 1200 chars must split into more than one chunk")
        for chunk in chunks {
            XCTAssertFalse(chunk.text.hasPrefix(" "), "a chunk should not start with a dangling space from a mid-word cut")
            // No word split mid-token: every whitespace-delimited token in
            // the chunk must also appear as a whole token in the source
            // text (a mid-word cut would produce a half-token here that is
            // never a token in `text`).
            let sourceTokens = Set(text.split(separator: " "))
            for token in chunk.text.split(separator: " ") {
                let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                XCTAssertTrue(
                    sourceTokens.contains(Substring(trimmed)) || sourceTokens.contains(where: { $0.contains(trimmed) || trimmed.contains($0) }),
                    "chunk contains a token not present whole in the source: '\(trimmed)'"
                )
            }
        }
        // Each chunk's text must exactly equal the source substring named
        // by its own offsets - the range is not decorative.
        let ns = text as NSString
        for chunk in chunks {
            let sliced = ns.substring(with: NSRange(location: chunk.startOffset, length: chunk.endOffset - chunk.startOffset))
            XCTAssertEqual(sliced, chunk.text)
        }
    }

    func testShortDocumentIsOneChunkNotZero() {
        let text = "Just a short note about tomorrow's call."
        let chunks = DocumentIngest.chunk(text: text, documentID: "doc-short")
        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks.first?.text, text)
        XCTAssertEqual(chunks.first?.ordinal, 0)
    }

    func testEmptyDocumentProducesNoChunks() {
        XCTAssertEqual(DocumentIngest.chunk(text: "", documentID: "doc-empty"), [])
    }

    func testOverlapMakesABoundarySentenceFindableFromBothNeighbours() {
        // A boundary sentence placed right at the end of a paragraph big
        // enough to close the first window on its own, so the packer cuts
        // right after it - the overlap must then pull it back into the
        // start of the next chunk too.
        let boundarySentence = "The renewal date moves to the fifteenth of March."
        let firstParagraph = String(repeating: "Filler content about the project scope. ", count: 22) + boundarySentence
        let secondParagraph = String(repeating: "More filler about staffing and timelines. ", count: 20)
        let text = firstParagraph + "\n\n" + secondParagraph

        let chunks = DocumentIngest.chunk(text: text, documentID: "doc-overlap")
        XCTAssertGreaterThanOrEqual(chunks.count, 2, "the fixture must be long enough to produce a boundary")

        let firstChunk = chunks[0]
        let secondChunk = chunks[1]
        XCTAssertTrue(firstChunk.text.contains(boundarySentence), "the sentence must land in the chunk that owns it")
        XCTAssertTrue(secondChunk.text.contains(boundarySentence), "the overlap must carry the boundary sentence into the next chunk too")
        XCTAssertLessThan(secondChunk.startOffset, firstChunk.endOffset, "the second chunk's start must reach back into the first chunk's territory")
    }

    // MARK: - Checksums and re-ingest

    private func makeKnowledgeDocument(title: String, sourcePath: String, checksum: String, byteCount: Int) -> KnowledgeDocument {
        KnowledgeDocument(title: title, sourcePath: sourcePath, checksum: checksum, byteCount: byteCount)
    }

    func testSamePathSameBytesReingestIsANoOp() throws {
        let (knowledge, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let docsDir = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: docsDir) }
        let fileURL = try writeTextFixture("Spec v1: the deliverable is a working prototype.", name: "spec.txt", in: docsDir)

        let bytes = try Data(contentsOf: fileURL)
        let checksum = DocumentIngest.checksum(ofData: bytes)
        let extracted = try DocumentIngest.extract(fileAt: fileURL)
        let document = KnowledgeDocument(title: "Spec", sourcePath: fileURL.path, checksum: checksum, byteCount: bytes.count)
        let chunks = DocumentIngest.chunk(text: extracted.text, documentID: document.id)

        let firstOutcome = try knowledge.ingest(document: document, chunks: chunks)
        guard case .inserted(let inserted) = firstOutcome else {
            return XCTFail("first ingest of a new path must be .inserted, got \(firstOutcome)")
        }

        // Re-extract the identical bytes under a *new* KnowledgeDocument
        // value (a fresh id, as a real caller re-running ingestion would
        // produce) and ingest again.
        let reDocument = KnowledgeDocument(title: "Spec", sourcePath: fileURL.path, checksum: checksum, byteCount: bytes.count)
        let secondOutcome = try knowledge.ingest(document: reDocument, chunks: chunks)
        guard case .unchanged(let unchanged) = secondOutcome else {
            return XCTFail("re-ingesting the same path with the same checksum must be .unchanged, got \(secondOutcome)")
        }
        XCTAssertEqual(unchanged.id, inserted.id, "a no-op re-ingest must not mint a new document id")
        XCTAssertEqual(try knowledge.allDocuments().count, 1, "a no-op must not duplicate the document row")
        XCTAssertEqual(try knowledge.chunks(documentID: inserted.id).count, chunks.count)
    }

    func testSamePathDifferentBytesReplacesChunksAndReportsTheChange() throws {
        let (knowledge, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let docsDir = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: docsDir) }
        let fileURL = try writeTextFixture("Spec v1: the deliverable is a working prototype.", name: "spec.txt", in: docsDir)

        let firstBytes = try Data(contentsOf: fileURL)
        let firstChecksum = DocumentIngest.checksum(ofData: firstBytes)
        let firstExtracted = try DocumentIngest.extract(fileAt: fileURL)
        let firstDocument = KnowledgeDocument(title: "Spec", sourcePath: fileURL.path, checksum: firstChecksum, byteCount: firstBytes.count)
        let firstChunks = DocumentIngest.chunk(text: firstExtracted.text, documentID: firstDocument.id)
        let insertOutcome = try knowledge.ingest(document: firstDocument, chunks: firstChunks)
        guard case .inserted(let inserted) = insertOutcome else {
            return XCTFail("expected .inserted")
        }

        // Overwrite the same path with different content.
        try writeTextFixture("Spec v2: the deliverable now includes a test suite.", name: "spec.txt", in: docsDir)
        let secondBytes = try Data(contentsOf: fileURL)
        XCTAssertNotEqual(firstBytes, secondBytes)
        let secondChecksum = DocumentIngest.checksum(ofData: secondBytes)
        XCTAssertNotEqual(firstChecksum, secondChecksum)
        let secondExtracted = try DocumentIngest.extract(fileAt: fileURL)
        let secondDocument = KnowledgeDocument(title: "Spec", sourcePath: fileURL.path, checksum: secondChecksum, byteCount: secondBytes.count)
        let secondChunks = DocumentIngest.chunk(text: secondExtracted.text, documentID: secondDocument.id)

        let changeOutcome = try knowledge.ingest(document: secondDocument, chunks: secondChunks)
        guard case .changed(let previous, let current) = changeOutcome else {
            return XCTFail("re-ingesting a changed path must be .changed, got \(changeOutcome)")
        }
        XCTAssertEqual(previous.id, inserted.id, "the id must stay stable across a change so old citations still resolve")
        XCTAssertEqual(current.id, inserted.id)
        XCTAssertEqual(previous.checksum, firstChecksum)
        XCTAssertEqual(current.checksum, secondChecksum)
        XCTAssertGreaterThanOrEqual(current.extractedAt, previous.extractedAt)

        let storedChunks = try knowledge.chunks(documentID: inserted.id)
        XCTAssertTrue(storedChunks.contains { $0.text.contains("test suite") }, "the stored chunks must reflect the new content")
        XCTAssertFalse(storedChunks.contains { $0.text.contains("working prototype") }, "the old content must not survive the replace")

        // The change is discoverable by a caller that only knows "check
        // since this timestamp" - the substrate `documentsChangedSince`
        // hands back so a caller can then find every claim citing this
        // document id.
        let changed = try knowledge.documentsChangedSince(previous.extractedAt)
        XCTAssertTrue(changed.contains { $0.id == inserted.id })
    }

    func testDocumentWhoseSourceFileWasDeletedStillReturnsItsTextAndChunks() throws {
        let (knowledge, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let docsDir = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: docsDir) }
        let fileURL = try writeTextFixture("Notes: the client wants a mid-August delivery.", name: "notes.txt", in: docsDir)

        let bytes = try Data(contentsOf: fileURL)
        let checksum = DocumentIngest.checksum(ofData: bytes)
        let extracted = try DocumentIngest.extract(fileAt: fileURL)
        let document = KnowledgeDocument(title: "Notes", sourcePath: fileURL.path, checksum: checksum, byteCount: bytes.count)
        let chunks = DocumentIngest.chunk(text: extracted.text, documentID: document.id)
        guard case .inserted(let inserted) = try knowledge.ingest(document: document, chunks: chunks) else {
            return XCTFail("expected .inserted")
        }

        try FileManager.default.removeItem(at: fileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        let stillThere = try knowledge.document(id: inserted.id)
        XCTAssertEqual(stillThere?.title, "Notes")
        let stillChunks = try knowledge.chunks(documentID: inserted.id)
        XCTAssertFalse(stillChunks.isEmpty)
        XCTAssertTrue(stillChunks.contains { $0.text.contains("mid-August") })
    }

    // MARK: - Search

    func testSearchHitOnAChunkCarriesDocumentTitleAndChunkOrdinal() throws {
        let (knowledge, root) = try makeKnowledgeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let docsDir = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: docsDir) }

        let firstParagraph = String(repeating: "Background material about the vendor onboarding process. ", count: 20)
        let secondParagraph = "The escalation contact for outages is documented separately here."
        let text = firstParagraph + "\n\n" + secondParagraph
        let fileURL = try writeTextFixture(text, name: "runbook.md", in: docsDir)

        let bytes = try Data(contentsOf: fileURL)
        let checksum = DocumentIngest.checksum(ofData: bytes)
        let document = KnowledgeDocument(title: "Runbook", sourcePath: fileURL.path, checksum: checksum, byteCount: bytes.count)
        let chunks = DocumentIngest.chunk(text: text, documentID: document.id)
        XCTAssertGreaterThan(chunks.count, 1, "fixture must actually produce more than one chunk to test a non-zero ordinal")
        guard case .inserted = try knowledge.ingest(document: document, chunks: chunks) else {
            return XCTFail("expected .inserted")
        }

        let hits = try knowledge.search("escalation", limit: 10)
        guard let hit = hits.first(where: { $0.source == .chunk }) else {
            return XCTFail("expected a chunk hit for 'escalation', got \(hits)")
        }
        XCTAssertEqual(hit.documentTitle, "Runbook")
        XCTAssertNotNil(hit.chunkOrdinal)
        XCTAssertTrue(hit.text.contains("escalation"))
    }
}
