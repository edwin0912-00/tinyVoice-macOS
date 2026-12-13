import XCTest
@testable import AEDWhisper

/// Tests for the D-22 notch assistant panel proposals state machine, key handling,
/// and rendering contracts under the notch.
@MainActor
final class NotchProposalsStateTests: XCTestCase {

    func testAppDelegateWiresPendingAcceptAndRejectToPersistentActions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("app-proposals-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        GlossaryProposals.storeURLOverride = root.appendingPathComponent("proposals.json")
        TermFixer.glossaryURLOverride = root.appendingPathComponent("glossary.json")
        defer {
            GlossaryProposals.storeURLOverride = nil
            TermFixer.glossaryURLOverride = nil
            try? FileManager.default.removeItem(at: root)
        }

        GlossaryProposals.propose(alias: "гібхаб", replacement: "GitHub", sightings: 2, example: "гібхаб")
        let app = AppDelegate()
        app.configureGlossaryProposalPanel()
        app.showPendingGlossaryProposals()
        XCTAssertEqual(app.glossaryProposalPanelForTesting.currentProposal?.source, "гібхаб")

        app.glossaryProposalPanelForTesting.acceptCurrentProposal()
        XCTAssertTrue(GlossaryProposals.pending().isEmpty)
        XCTAssertEqual(TermFixer.loadGlossary().aliases["гібхаб"], "GitHub")

        GlossaryProposals.propose(alias: "хибний", replacement: "Wrong", sightings: 2, example: "хибний")
        app.showPendingGlossaryProposals()
        app.glossaryProposalPanelForTesting.rejectCurrentProposal()
        XCTAssertTrue(GlossaryProposals.pending().isEmpty)
        XCTAssertNil(TermFixer.loadGlossary().aliases["хибний"])
    }

    func testAppDelegateRestoresAProposalWhenAcceptCannotPersist() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("app-proposal-failure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blocked = root.appendingPathComponent("not-a-directory")
        try Data("blocked".utf8).write(to: blocked)
        GlossaryProposals.storeURLOverride = root.appendingPathComponent("proposals.json")
        TermFixer.glossaryURLOverride = blocked.appendingPathComponent("glossary.json")
        defer {
            GlossaryProposals.storeURLOverride = nil
            TermFixer.glossaryURLOverride = nil
            try? FileManager.default.removeItem(at: root)
        }

        GlossaryProposals.propose(alias: "клод", replacement: "Claude", sightings: 2, example: "клод")
        let app = AppDelegate()
        app.configureGlossaryProposalPanel()
        app.showPendingGlossaryProposals()
        app.glossaryProposalPanelForTesting.acceptCurrentProposal()

        XCTAssertEqual(app.glossaryProposalPanelForTesting.currentProposal?.source, "клод")
        XCTAssertEqual(GlossaryProposals.pending().first?.source, "клод")
    }

    private func makeProposal(
        source: String,
        replacement: String,
        kind: GlossaryProposals.Kind = .alias,
        sightings: Int = 2
    ) -> GlossaryProposals.Proposal {
        GlossaryProposals.Proposal(
            source: source,
            replacement: replacement,
            kind: kind,
            sightings: sightings,
            example: "\(source) example",
            proposedAt: Date()
        )
    }

    private func makeController() -> NotchAssistantPanelController {
        let controller = NotchAssistantPanelController()
        controller.apertureProvider = { CGRect(x: 771, y: 1085, width: 185, height: 32) }
        return controller
    }

    func testProposalRowTextFormatsAliasToTermWithPlainHyphen() {
        let proposal = makeProposal(source: "гібхаб", replacement: "GitHub")
        let rowText = NotchAssistantPanelController.proposalRowText(for: proposal)
        XCTAssertEqual(rowText, "гібхаб -> GitHub?")
        // Decision 26: plain hyphens only, no em-dash or en-dash.
        XCTAssertFalse(rowText.contains("—"), "no em-dash permitted")
        XCTAssertFalse(rowText.contains("–"), "no en-dash permitted")
    }

    func testShowProposalsDisplaysFirstProposalAndRemainingCount() {
        let controller = makeController()
        let p1 = makeProposal(source: "гібхаб", replacement: "GitHub")
        let p2 = makeProposal(source: "гема", replacement: "Gemma")
        let p3 = makeProposal(source: "клод", replacement: "Claude")

        controller.showProposals([p1, p2, p3])

        XCTAssertEqual(controller.presented, .proposals(current: p1, remaining: 2))
        XCTAssertEqual(controller.currentProposal, p1)
        XCTAssertEqual(controller.remainingProposalsCount, 2)
        XCTAssertEqual(controller.proposalRowText, "гібхаб -> GitHub?")
        XCTAssertEqual(controller.proposalCaptionText, "2 more")
    }

    func testShowProposalsWithEmptyListIsNoOp() {
        let controller = makeController()
        controller.present(.hidden)
        controller.showProposals([])
        XCTAssertEqual(controller.presented, .hidden)
    }

    func testAcceptAdvancesAndInvokesCallback() {
        let controller = makeController()
        let p1 = makeProposal(source: "гібхаб", replacement: "GitHub")
        let p2 = makeProposal(source: "гема", replacement: "Gemma")
        controller.showProposals([p1, p2])

        var accepted: [GlossaryProposals.Proposal] = []
        controller.onProposalAccepted = { accepted.append($0) }

        controller.acceptCurrentProposal()

        XCTAssertEqual(accepted, [p1])
        XCTAssertEqual(controller.presented, .proposals(current: p2, remaining: 0))
        XCTAssertEqual(controller.currentProposal, p2)
        XCTAssertEqual(controller.remainingProposalsCount, 0)
        XCTAssertEqual(controller.proposalRowText, "гема -> Gemma?")
        XCTAssertEqual(controller.proposalCaptionText, "")
    }

    func testRejectAdvancesAndInvokesCallback() {
        let controller = makeController()
        let p1 = makeProposal(source: "гібхаб", replacement: "GitHub")
        let p2 = makeProposal(source: "гема", replacement: "Gemma")
        controller.showProposals([p1, p2])

        var rejected: [GlossaryProposals.Proposal] = []
        controller.onProposalRejected = { rejected.append($0) }

        controller.rejectCurrentProposal()

        XCTAssertEqual(rejected, [p1])
        XCTAssertEqual(controller.presented, .proposals(current: p2, remaining: 0))
        XCTAssertEqual(controller.currentProposal, p2)
        XCTAssertEqual(controller.proposalRowText, "гема -> Gemma?")
    }

    func testSkipAdvancesWithoutCallback() {
        let controller = makeController()
        let p1 = makeProposal(source: "гібхаб", replacement: "GitHub")
        let p2 = makeProposal(source: "гема", replacement: "Gemma")
        controller.showProposals([p1, p2])

        var acceptedCalled = false
        var rejectedCalled = false
        controller.onProposalAccepted = { _ in acceptedCalled = true }
        controller.onProposalRejected = { _ in rejectedCalled = true }

        controller.skipCurrentProposal()

        XCTAssertFalse(acceptedCalled, "skip must not trigger onProposalAccepted")
        XCTAssertFalse(rejectedCalled, "skip must not trigger onProposalRejected")
        XCTAssertEqual(controller.presented, .proposals(current: p2, remaining: 0))
        XCTAssertEqual(controller.currentProposal, p2)
    }

    func testLastDecisionRestoresPreviousStateFromAccept() {
        let controller = makeController()
        let priorState = NotchPanelState.transcript([
            NotchTranscriptRow(speaker: "You", text: "meeting transcript line")
        ])
        controller.present(priorState)

        let p1 = makeProposal(source: "гібхаб", replacement: "GitHub")
        controller.showProposals([p1])
        XCTAssertEqual(controller.presented, .proposals(current: p1, remaining: 0))

        controller.acceptCurrentProposal()

        XCTAssertEqual(controller.presented, priorState)
    }

    func testLastDecisionRestoresPreviousStateFromReject() {
        let controller = makeController()
        controller.present(.hidden)

        let p1 = makeProposal(source: "гібхаб", replacement: "GitHub")
        controller.showProposals([p1])
        XCTAssertEqual(controller.presented, .proposals(current: p1, remaining: 0))

        controller.rejectCurrentProposal()

        XCTAssertEqual(controller.presented, .hidden)
    }

    func testLastDecisionRestoresPreviousStateFromSkip() {
        let controller = makeController()
        controller.present(.hidden)

        let p1 = makeProposal(source: "гібхаб", replacement: "GitHub")
        controller.showProposals([p1])
        XCTAssertEqual(controller.presented, .proposals(current: p1, remaining: 0))

        controller.skipCurrentProposal()

        XCTAssertEqual(controller.presented, .hidden)
    }

    func testKeyHandlingReturnAccepts() {
        let controller = makeController()
        let p1 = makeProposal(source: "p1", replacement: "r1")
        let p2 = makeProposal(source: "p2", replacement: "r2")
        controller.showProposals([p1, p2])

        var accepted: [GlossaryProposals.Proposal] = []
        controller.onProposalAccepted = { accepted.append($0) }

        let handled = controller.handleKey(characters: "\r")

        XCTAssertTrue(handled)
        XCTAssertEqual(accepted, [p1])
        XCTAssertEqual(controller.presented, .proposals(current: p2, remaining: 0))
    }

    func testKeyHandlingEscapeRejects() {
        let controller = makeController()
        let p1 = makeProposal(source: "p1", replacement: "r1")
        let p2 = makeProposal(source: "p2", replacement: "r2")
        controller.showProposals([p1, p2])

        var rejected: [GlossaryProposals.Proposal] = []
        controller.onProposalRejected = { rejected.append($0) }

        let handled = controller.handleKey(characters: "\u{1b}")

        XCTAssertTrue(handled)
        XCTAssertEqual(rejected, [p1])
        XCTAssertEqual(controller.presented, .proposals(current: p2, remaining: 0))
    }

    func testKeyHandlingRightArrowSkips() {
        let controller = makeController()
        let p1 = makeProposal(source: "p1", replacement: "r1")
        let p2 = makeProposal(source: "p2", replacement: "r2")
        controller.showProposals([p1, p2])

        var callbackFired = false
        controller.onProposalAccepted = { _ in callbackFired = true }
        controller.onProposalRejected = { _ in callbackFired = true }

        let arrowChar = String(utf16CodeUnits: [unichar(NSRightArrowFunctionKey)], count: 1)
        let handled = controller.handleKey(characters: arrowChar)

        XCTAssertTrue(handled)
        XCTAssertFalse(callbackFired)
        XCTAssertEqual(controller.presented, .proposals(current: p2, remaining: 0))
    }

    func testKeyHandlingIgnoredWhenNotShowingProposals() {
        let controller = makeController()
        controller.present(.hidden)
        XCTAssertFalse(controller.handleKey(characters: "\r"))
        XCTAssertFalse(controller.handleKey(characters: "\u{1b}"))
    }

    func testFullSequenceAcceptSkipRejectRestoresPreviousAnswersState() {
        let controller = makeController()
        let priorState = NotchPanelState.answers(
            transcript: [NotchTranscriptRow(segmentID: "s1", speaker: "You", text: "roadmap discussion")],
            callouts: []
        )
        controller.present(priorState)

        let p1 = makeProposal(source: "p1", replacement: "r1")
        let p2 = makeProposal(source: "p2", replacement: "r2")
        let p3 = makeProposal(source: "p3", replacement: "r3")
        let p4 = makeProposal(source: "p4", replacement: "r4")

        controller.showProposals([p1, p2, p3, p4])
        XCTAssertEqual(controller.presented, .proposals(current: p1, remaining: 3))

        var accepted: [GlossaryProposals.Proposal] = []
        var rejected: [GlossaryProposals.Proposal] = []
        controller.onProposalAccepted = { accepted.append($0) }
        controller.onProposalRejected = { rejected.append($0) }

        // Step 1: Accept p1
        controller.accept()
        XCTAssertEqual(accepted, [p1])
        XCTAssertEqual(controller.presented, .proposals(current: p2, remaining: 2))

        // Step 2: Skip p2
        controller.skip()
        XCTAssertEqual(accepted, [p1])
        XCTAssertTrue(rejected.isEmpty)
        XCTAssertEqual(controller.presented, .proposals(current: p3, remaining: 1))

        // Step 3: Reject p3
        controller.reject()
        XCTAssertEqual(rejected, [p3])
        XCTAssertEqual(controller.presented, .proposals(current: p4, remaining: 0))

        // Step 4: Accept p4 (last decision)
        controller.accept()
        XCTAssertEqual(accepted, [p1, p4])
        XCTAssertEqual(controller.presented, priorState)
    }

    func testRenderingHierarchyButtonsFontsAndColours() throws {
        let controller = makeController()
        let p1 = makeProposal(source: "гібхаб", replacement: "GitHub")
        let p2 = makeProposal(source: "p2", replacement: "r2")
        let p3 = makeProposal(source: "p3", replacement: "r3")
        let p4 = makeProposal(source: "p4", replacement: "r4")

        controller.showProposals([p1, p2, p3, p4])

        // Width invariant: 520 pt, same as .answers
        XCTAssertEqual(NotchAssistantPanelController.width, 520)

        // Find labels and buttons in container hierarchy
        let container = controller.debugContainer
        let buttons: [NSButton] = findSubviews(in: container, ofType: NSButton.self)
        let labels: [NSTextField] = findSubviews(in: container, ofType: NSTextField.self)

        let yesButton = try XCTUnwrap(buttons.first(where: { $0.title == "Yes" }))
        let noButton = try XCTUnwrap(buttons.first(where: { $0.title == "No" }))

        XCTAssertEqual(yesButton.keyEquivalent, "\r")
        XCTAssertEqual(noButton.keyEquivalent, "\u{1b}")
        XCTAssertEqual(yesButton.contentTintColor, NotchAssistantPanelController.youColour)
        XCTAssertEqual(noButton.contentTintColor, DesignTokens.Color.textSecondary)

        let rowLabel = try XCTUnwrap(labels.first(where: { $0.stringValue == "гібхаб -> GitHub?" }))
        XCTAssertEqual(rowLabel.font, DesignTokens.Font.body)

        let captionLabel = try XCTUnwrap(labels.first(where: { $0.stringValue == "3 more" }))
        XCTAssertEqual(captionLabel.font, DesignTokens.Font.caption)
        XCTAssertEqual(captionLabel.textColor, DesignTokens.Color.textSecondary)

        // Perform click on Yes button advances
        var accepted: [GlossaryProposals.Proposal] = []
        controller.onProposalAccepted = { accepted.append($0) }
        yesButton.performClick(self)

        XCTAssertEqual(accepted, [p1])
        XCTAssertEqual(controller.presented, .proposals(current: p2, remaining: 2))
    }

    func testNSEventKeyDownHandling() throws {
        let controller = makeController()
        let p1 = makeProposal(source: "p1", replacement: "r1")
        let p2 = makeProposal(source: "p2", replacement: "r2")
        let p3 = makeProposal(source: "p3", replacement: "r3")
        controller.showProposals([p1, p2, p3])

        var accepted: [GlossaryProposals.Proposal] = []
        var rejected: [GlossaryProposals.Proposal] = []
        controller.onProposalAccepted = { accepted.append($0) }
        controller.onProposalRejected = { rejected.append($0) }

        // Return keyEvent (keyCode 36)
        let returnEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ))
        XCTAssertTrue(controller.handleKeyDown(returnEvent))
        XCTAssertEqual(accepted, [p1])
        XCTAssertEqual(controller.presented, .proposals(current: p2, remaining: 1))

        // Right arrow keyEvent (keyCode 124)
        let rightArrowEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: String(utf16CodeUnits: [unichar(NSRightArrowFunctionKey)], count: 1),
            charactersIgnoringModifiers: String(utf16CodeUnits: [unichar(NSRightArrowFunctionKey)], count: 1),
            isARepeat: false,
            keyCode: 124
        ))
        XCTAssertTrue(controller.handleKeyDown(rightArrowEvent))
        XCTAssertEqual(accepted, [p1])
        XCTAssertTrue(rejected.isEmpty)
        XCTAssertEqual(controller.presented, .proposals(current: p3, remaining: 0))

        // Escape keyEvent (keyCode 53)
        let escapeEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false,
            keyCode: 53
        ))
        XCTAssertTrue(controller.handleKeyDown(escapeEvent))
        XCTAssertEqual(rejected, [p3])
        XCTAssertEqual(controller.presented, .hidden)
    }

    private func findSubviews<T: NSView>(in root: NSView, ofType type: T.Type) -> [T] {
        var result: [T] = []
        if let match = root as? T {
            result.append(match)
        }
        for subview in root.subviews {
            result.append(contentsOf: findSubviews(in: subview, ofType: type))
        }
        return result
    }
}
