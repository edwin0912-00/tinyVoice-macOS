import XCTest
import AppKit
@testable import AEDWhisper

private typealias NotchAssistantPanel = NotchAssistantPanelController

private extension NotchPanelState {
    static func watches(_ rows: [NotchTranscriptRow]) -> NotchPanelState {
        .transcript(rows)
    }
}

@MainActor
final class NotchRowsTests: XCTestCase {

    func testTranscriptRevisionsReplaceOnlyTheirOwnRow() {
        var rows = [NotchTranscriptRow]()
        rows.upsert(NotchTranscriptRow(segmentID: "a", speaker: "You", text: "Find a"))
        rows.upsert(NotchTranscriptRow(segmentID: "b", speaker: "Speaker", text: "Another thought"))
        rows.upsert(NotchTranscriptRow(segmentID: "a", speaker: "You", text: "Find a cake recipe"))
        XCTAssertEqual(rows.map(\.text), ["Find a cake recipe", "Another thought"])
        rows.upsert(NotchTranscriptRow(speaker: "You", text: "Unkeyed first"))
        rows.upsert(NotchTranscriptRow(speaker: "You", text: "Unkeyed second"))
        XCTAssertEqual(rows.count, 4, "Unkeyed rows must not collapse into one")
    }

    private func allTextFields(in view: NSView) -> [NSTextField] {
        var fields: [NSTextField] = []
        if let tf = view as? NSTextField {
            fields.append(tf)
        }
        for subview in view.subviews {
            fields.append(contentsOf: allTextFields(in: subview))
        }
        return fields
    }

    /// 1. Row "4." is not rendered; "4 people" is; update replacing "4." with "чотири людини" shows 1 row.
    func testRowWithoutLettersNotRenderedUntilUpdatedWithWords() {
        let digitRow = NotchTranscriptRow(segmentID: "seg-1", speaker: "You", text: "4.")
        XCTAssertFalse(digitRow.containsLetters, "Row with only digits and punctuation must not contain letters")

        let modelStateDigit = NotchAssistantPanelModel.state(
            level: .watching,
            panelEnabled: true,
            isRecording: true,
            transcript: [digitRow],
            observations: .empty
        )
        XCTAssertEqual(modelStateDigit, .transcript([]), "Model must omit transcript rows without letters")

        let controller = NotchAssistantPanelController()
        controller.apertureProvider = { CGRect(x: 771, y: 1085, width: 185, height: 32) }
        controller.present(.watches([digitRow]))

        let fieldsInitial = allTextFields(in: controller.debugContainer)
        let renderedDigitRows = fieldsInitial.filter { $0.stringValue.contains("4.") }
        XCTAssertTrue(renderedDigitRows.isEmpty, "Row '4.' must not be rendered")

        let wordsRow = NotchTranscriptRow(segmentID: "seg-2", speaker: "You", text: "4 people")
        XCTAssertTrue(wordsRow.containsLetters, "Row '4 people' contains letters")

        let modelStateWords = NotchAssistantPanelModel.state(
            level: .watching,
            panelEnabled: true,
            isRecording: true,
            transcript: [wordsRow],
            observations: .empty
        )
        XCTAssertEqual(modelStateWords, .transcript([wordsRow]))

        controller.present(.watches([wordsRow]))
        let fieldsWords = allTextFields(in: controller.debugContainer)
        let renderedWordsRows = fieldsWords.filter { $0.stringValue.contains("4 people") }
        XCTAssertEqual(renderedWordsRows.count, 1, "Row '4 people' must be rendered")

        // Update replacing "4." with "чотири людини" for the same segment ID shows 1 row
        controller.present(.watches([digitRow]))
        let fieldsBeforeUpdate = allTextFields(in: controller.debugContainer)
        XCTAssertTrue(fieldsBeforeUpdate.filter { $0.stringValue.contains("4.") }.isEmpty)

        let updatedRow = NotchTranscriptRow(segmentID: "seg-1", speaker: "You", text: "чотири людини")
        XCTAssertTrue(updatedRow.containsLetters)
        controller.present(.watches([updatedRow]))

        let fieldsAfterUpdate = allTextFields(in: controller.debugContainer)
        let renderedUpdatedRows = fieldsAfterUpdate.filter { $0.stringValue.contains("чотири людини") }
        XCTAssertEqual(renderedUpdatedRows.count, 1, "Update replacing '4.' with 'чотири людини' must show exactly 1 row")
    }

    /// 2. 300+ char Ukrainian sentence in .answers as callout and transcript row:
    /// every NSTextField in container's view tree has lineBreakMode == .byWordWrapping,
    /// maximumNumberOfLines == 0, and preferredMaxLayoutWidth <= NotchAssistantPanel.width - insets,
    /// and after layoutSubtreeIfNeeded() no text field frame extends past container bounds.
    func testLongUkrainianSentenceWrapsAndDoesNotExtendPastContainerBounds() {
        let longSentence = "У цьому великому оновленні ми представляємо надзвичайно важливі покращення інтерфейсу та взаємодії під вирізом екрана, які гарантують бездоганне відображення навіть найдовших речень без будь-якого обрізання країв тексту, із повним автоматичним переносом слів та збереженням усіх просторових відступів і меж вікна."
        XCTAssertGreaterThan(longSentence.count, 300, "Sentence must have 300+ characters")

        let transcriptRow = NotchTranscriptRow(segmentID: "seg-ukr", speaker: "You", text: longSentence)
        let callout = AssistantPanelRow(
            kind: .topic,
            text: longSentence,
            source: "довге джерело",
            isGuess: false,
            anchorSegmentID: "seg-ukr"
        )

        let controller = NotchAssistantPanelController()
        controller.apertureProvider = { CGRect(x: 771, y: 1085, width: 185, height: 32) }
        controller.present(.answers(transcript: [transcriptRow], callouts: [callout]))

        let container = controller.debugContainer
        container.layoutSubtreeIfNeeded()

        let fields = allTextFields(in: container)
        XCTAssertFalse(fields.isEmpty, "Container must have text fields")

        let maxAllowedWidth = NotchAssistantPanel.width - NotchAssistantPanel.horizontalInset

        for tf in fields {
            XCTAssertEqual(
                tf.lineBreakMode,
                .byWordWrapping,
                "Field '\(tf.stringValue.prefix(20))' must have lineBreakMode == .byWordWrapping"
            )
            XCTAssertEqual(
                tf.maximumNumberOfLines,
                0,
                "Field '\(tf.stringValue.prefix(20))' must have maximumNumberOfLines == 0"
            )
            XCTAssertLessThanOrEqual(
                tf.preferredMaxLayoutWidth,
                maxAllowedWidth,
                "Field '\(tf.stringValue.prefix(20))' preferredMaxLayoutWidth (\(tf.preferredMaxLayoutWidth)) must be <= \(maxAllowedWidth)"
            )

            let frameInContainer = tf.convert(tf.bounds, to: container)
            XCTAssertGreaterThanOrEqual(
                frameInContainer.minX,
                0,
                "Field '\(tf.stringValue.prefix(20))' minX (\(frameInContainer.minX)) must be >= 0"
            )
            XCTAssertLessThanOrEqual(
                frameInContainer.maxX,
                container.bounds.width + 0.5,
                "Field '\(tf.stringValue.prefix(20))' maxX (\(frameInContainer.maxX)) must be <= container bounds width (\(container.bounds.width))"
            )
        }
    }

    /// 3. Existing states render with ordinary rows (.watches and .answers).
    func testExistingStatesRenderWithOrdinaryRows() {
        let controller = NotchAssistantPanelController()
        controller.apertureProvider = { CGRect(x: 771, y: 1085, width: 185, height: 32) }

        // Test .watches
        let watchRows = [
            NotchTranscriptRow(segmentID: "w1", speaker: "You", text: "Hello from you"),
            NotchTranscriptRow(segmentID: "w2", speaker: "Guest Speaker", text: "Hello from guest")
        ]
        controller.present(.watches(watchRows))
        XCTAssertEqual(controller.presented, .watches(watchRows))

        let watchContainer = controller.debugContainer
        watchContainer.layoutSubtreeIfNeeded()
        let watchFields = allTextFields(in: watchContainer)
        let youFound = watchFields.contains { $0.stringValue.contains("Hello from you") }
        let guestFound = watchFields.contains { $0.stringValue.contains("Hello from guest") }
        XCTAssertTrue(youFound, "Ordinary row for 'You' renders in .watches")
        XCTAssertTrue(guestFound, "Ordinary row for guest renders in .watches")

        // Test .answers
        let answerRows = [
            NotchTranscriptRow(segmentID: "a1", speaker: "You", text: "We need a plan"),
            NotchTranscriptRow(segmentID: "a2", speaker: "Guest Speaker", text: "Plan is ready")
        ]
        let callouts = [
            AssistantPanelRow(
                kind: .topic,
                text: "Project Plan",
                source: "calendar",
                isGuess: false,
                anchorSegmentID: "a2"
            )
        ]
        controller.present(.answers(transcript: answerRows, callouts: callouts))
        XCTAssertEqual(controller.presented, .answers(transcript: answerRows, callouts: callouts))

        let answerContainer = controller.debugContainer
        answerContainer.layoutSubtreeIfNeeded()
        let answerFields = allTextFields(in: answerContainer)
        let ansRowFound = answerFields.contains { $0.stringValue.contains("Plan is ready") }
        XCTAssertTrue(ansRowFound, "Ordinary transcript row renders in .answers")
        XCTAssertEqual(controller.presentedCallout?.callout.text, "Project Plan")
    }

    func testNewMeetingDoesNotAnimateThePreviousMeetingsTextAsAGhost() {
        let controller = NotchAssistantPanelController()
        controller.apertureProvider = { CGRect(x: 771, y: 1085, width: 185, height: 32) }
        let previous = NotchTranscriptRow(segmentID: "reused-id", speaker: "You", text: "previous meeting transcript")
        let current = NotchTranscriptRow(segmentID: "reused-id", speaker: "You", text: "new meeting transcript")

        controller.present(.transcript([previous]))
        controller.present(.hidden)
        controller.present(.transcript([current]))

        let fields = allTextFields(in: controller.debugContainer)
        XCTAssertEqual(fields.filter { $0.stringValue.contains(current.text) }.count, 1)
        XCTAssertTrue(
            fields.allSatisfy { !$0.stringValue.contains(previous.text) },
            "A new meeting must not animate the prior meeting's text as a ghost"
        )
    }

    func testRollingLaneWindowDoesNotGhostRetainedSegments() {
        let controller = NotchAssistantPanelController()
        controller.apertureProvider = { CGRect(x: 771, y: 1085, width: 185, height: 32) }
        let a = NotchTranscriptRow(segmentID: "a", speaker: "You", text: "row A")
        let b = NotchTranscriptRow(segmentID: "b", speaker: "You", text: "row B")
        let c = NotchTranscriptRow(segmentID: "c", speaker: "You", text: "row C")
        let d = NotchTranscriptRow(segmentID: "d", speaker: "You", text: "row D")
        let e = NotchTranscriptRow(segmentID: "e", speaker: "You", text: "row E")

        controller.present(.transcript([a, b, c, d]))
        controller.present(.transcript([b, c, d, e]))

        let fields = allTextFields(in: controller.debugContainer)
        for text in [b.text, c.text, d.text, e.text] {
            XCTAssertEqual(fields.filter { $0.stringValue.contains(text) }.count, 1, "\(text) should render once")
        }
        XCTAssertTrue(fields.allSatisfy { !$0.stringValue.contains(a.text) }, "the evicted row must not ghost")
    }

    func testSameSegmentRevisionStillShowsThePreviousTextBriefly() {
        let controller = NotchAssistantPanelController()
        controller.apertureProvider = { CGRect(x: 771, y: 1085, width: 185, height: 32) }
        let partial = NotchTranscriptRow(segmentID: "partial", speaker: "You", text: "we launch Fr")
        let revised = NotchTranscriptRow(segmentID: "partial", speaker: "You", text: "we launch Friday")

        controller.present(.transcript([partial]))
        controller.present(.transcript([revised]))

        let fields = allTextFields(in: controller.debugContainer)
        XCTAssertEqual(fields.filter { $0.stringValue == partial.text }.count, 1)
        XCTAssertEqual(fields.filter { $0.stringValue.contains(revised.text) }.count, 1)
    }
}
