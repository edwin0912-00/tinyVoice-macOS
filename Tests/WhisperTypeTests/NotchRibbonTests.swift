import XCTest
@testable import AEDWhisper

/// 30 October, the owner's picks: the assistant lives under the notch as
/// one line ("A - Стрічка"), it answers questions from the call, keeps the
/// live summary and hints what to say, and a line stays until the
/// conversation moves on. The ribbon is the default shape of the panel.
final class NotchRibbonTests: XCTestCase {
    private func row(_ kind: AssistantPanelRowKind, _ text: String, source: String = "") -> AssistantPanelRow {
        AssistantPanelRow(kind: kind, text: text, source: source, isGuess: false)
    }

    func testTheRibbonIsTheDefaultLayout() {
        let defaults = UserDefaults(suiteName: "NotchRibbonTests-\(UUID().uuidString)")!
        XCTAssertEqual(NotchAssistantPanelSettings.layout(defaults: defaults), .ribbon)
        NotchAssistantPanelSettings.setLayout(.lanes, defaults: defaults)
        XCTAssertEqual(NotchAssistantPanelSettings.layout(defaults: defaults), .lanes)
    }

    func testAnAnswerWinsOverEverythingAndCarriesItsSource() {
        let rows = [
            row(.topic, "Запуск Pack 44 · шрифти до середи"),
            row(.unansweredQuestion, "Скільки коштував редизайн?", source: "Оля"),
            row(.contradiction, "Він сказав до п'ятниці", source: "раніше: до середи"),
            row(.answerStatement, "€4 200, рахунок 12.09.", source: "нотатки 12.09"),
        ]
        XCTAssertEqual(NotchRibbonModel.ribbon(from: rows),
                       NotchRibbon(tone: .answer, primary: "€4 200, рахунок 12.09.", secondary: "нотатки 12.09",
                                   question: "Скільки коштував редизайн?"))
    }

    func testAContradictionIsAHintWithTheEarlierClaimUnderIt() {
        let rows = [
            row(.topic, "Запуск Pack 44"),
            row(.unansweredQuestion, "Коли запуск?", source: "Оля"),
            row(.contradiction, "Він сказав до п'ятниці", source: "раніше: до середи"),
        ]
        XCTAssertEqual(NotchRibbonModel.ribbon(from: rows),
                       NotchRibbon(tone: .hint, primary: "Він сказав до п'ятниці", secondary: "раніше: до середи"))
    }

    func testAQuestionWaitingOnHimIsAHintAndTheSummaryHoldsBetweenMoments() {
        let waiting = [row(.topic, "Запуск Pack 44"), row(.unansweredQuestion, "Коли запуск?", source: "Оля")]
        XCTAssertEqual(NotchRibbonModel.ribbon(from: waiting),
                       NotchRibbon(tone: .hint, primary: "Коли запуск?", secondary: "Оля"))
        let quiet = [row(.topic, "Запуск Pack 44 · шрифти до середи")]
        XCTAssertEqual(NotchRibbonModel.ribbon(from: quiet),
                       NotchRibbon(tone: .summary, primary: "Запуск Pack 44 · шрифти до середи", secondary: nil))
        XCTAssertNil(NotchRibbonModel.ribbon(from: []))
    }

    func testThePanelStateIsARibbonOrNothingNeverTheLanes() {
        let rows = AssistantPanelContent.rows([row(.topic, "Запуск Pack 44"), row(.unansweredQuestion, "Коли запуск?", source: "Оля")])
        let transcript = [NotchTranscriptRow(segmentID: "s1", speaker: "Оля", text: "Коли запуск?")]
        let answering = NotchAssistantPanelModel.state(level: .answering, panelEnabled: true, isRecording: true,
                                                      transcript: transcript, observations: rows, layout: .ribbon)
        XCTAssertEqual(answering, .ribbon(NotchRibbon(tone: .hint, primary: "Коли запуск?", secondary: "Оля")))
        let watching = NotchAssistantPanelModel.state(level: .watching, panelEnabled: true, isRecording: true,
                                                     transcript: transcript, observations: rows, layout: .ribbon)
        XCTAssertEqual(watching, .ribbon(NotchRibbon(tone: .summary, primary: "Запуск Pack 44", secondary: nil)))
        let nothingYet = NotchAssistantPanelModel.state(level: .answering, panelEnabled: true, isRecording: true,
                                                       transcript: transcript, observations: .empty, layout: .ribbon)
        XCTAssertEqual(nothingYet, .hidden, "no transcript lanes under the notch any more")
        let off = NotchAssistantPanelModel.state(level: .off, panelEnabled: true, isRecording: true,
                                                transcript: transcript, observations: rows, layout: .ribbon)
        XCTAssertEqual(off, .hidden)
    }

    // MARK: - 31 October, the owner's three polish picks

    func testAGuessedAnswerEchoesTheQuestionAndIsMarked() throws {
        let rows = [
            row(.unansweredQuestion, "Скільки коштував редизайн?", source: "Оля"),
            AssistantPanelRow(kind: .answerStatement, text: "Схоже, €4 200", source: "", isGuess: true),
        ]
        let ribbon = try XCTUnwrap(NotchRibbonModel.ribbon(from: rows))
        XCTAssertEqual(ribbon.question, "Скільки коштував редизайн?")
        XCTAssertTrue(ribbon.isGuess)
        XCTAssertNil(ribbon.secondary)
        XCTAssertEqual(NotchRibbonWording.mutedLine(for: ribbon), "до «Скільки коштував редизайн?»")
    }

    func testABrainCalloutEchoesNoQuestion() throws {
        let rows = [
            row(.unansweredQuestion, "Коли запуск?", source: "Оля"),
            row(.brainCallout, "Запуск був перенесений на п'ятницю", source: "tinyBrain"),
        ]
        let ribbon = try XCTUnwrap(NotchRibbonModel.ribbon(from: rows))
        XCTAssertNil(ribbon.question)
        XCTAssertEqual(NotchRibbonWording.mutedLine(for: ribbon), "tinyBrain")
    }

    func testTheMutedLineIsTheQuestionThenTheSourceInTheRibbonsLanguage() {
        let ukrainian = NotchRibbon(tone: .answer, primary: "€4 200, рахунок 12.09.", secondary: "нотатки 12.09",
                                    question: "Скільки коштував редизайн?")
        XCTAssertEqual(NotchRibbonWording.mutedLine(for: ukrainian), "до «Скільки коштував редизайн?» · нотатки 12.09")
        let english = NotchRibbon(tone: .answer, primary: "€4,200, invoice 12.09.", secondary: "notes 12.09",
                                  question: "How much was the redesign?")
        XCTAssertEqual(NotchRibbonWording.mutedLine(for: english), "re \u{201C}How much was the redesign?\u{201D} · notes 12.09")
        let long = NotchRibbon(tone: .answer, primary: "так", secondary: nil,
                               question: String(repeating: "дуже ", count: 20) + "довге питання?")
        XCTAssertEqual(NotchRibbonWording.mutedLine(for: long)?.count, "до «».".count + 48)
        XCTAssertNil(NotchRibbonWording.mutedLine(for: NotchRibbon(tone: .summary, primary: "Запуск", secondary: nil)))
    }

    func testTheFactsInALineAreFoundAndALoneDigitIsNot() {
        let text = "€4 200, рахунок 12.09. Домовились на €4 000 + 5% за терміни о 21:09"
        XCTAssertEqual(NotchRibbonFacts.ranges(in: text).map { String(text[$0]) }, ["€4 200", "12.09", "€4 000", "5%"])
        XCTAssertEqual(NotchRibbonFacts.ranges(in: "Він сказав до п'ятниці").count, 0)
        XCTAssertEqual(NotchRibbonFacts.ranges(in: "варіант 1 і 2").count, 0)
        XCTAssertEqual(NotchRibbonFacts.ranges(in: "Pack 44 ships at 10:30").map { String("Pack 44 ships at 10:30"[$0]) }, ["44", "10:30"])
    }

    func testTheToneLabelFollowsTheRibbonsLanguage() {
        XCTAssertEqual(NotchRibbonWording.label(for: NotchRibbon(tone: .answer, primary: "€4 200, рахунок 12.09.", secondary: nil)), "відповідь")
        XCTAssertEqual(NotchRibbonWording.label(for: NotchRibbon(tone: .hint, primary: "He said Friday, you said Wednesday", secondary: nil)), "hint")
        XCTAssertEqual(NotchRibbonWording.label(for: NotchRibbon(tone: .summary, primary: "Запуск Pack 44 · шрифти до середи", secondary: nil)), "конспект")
    }

    @MainActor
    func testTheDrawnRibbonCarriesTheLabelTheHeavierFactsAndTheRingForAGuess() throws {
        let controller = NotchAssistantPanelController()
        let ribbon = NotchRibbon(tone: .answer, primary: "Схоже, €4 200", secondary: "нотатки", question: "Скільки?", isGuess: true)
        controller.present(.ribbon(ribbon))
        defer { controller.present(.hidden) }
        let view = try XCTUnwrap(controller.contentViewForTesting)
        let fields = Self.textFields(in: view)
        let line = try XCTUnwrap(fields.first { $0.attributedStringValue.string.hasSuffix("Схоже, €4 200") })
        let drawn = line.attributedStringValue
        XCTAssertTrue(drawn.string.hasPrefix("відповідь  "), drawn.string)
        let labelFont = try XCTUnwrap(drawn.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(labelFont.pointSize, 9.5)
        let factStart = (drawn.string as NSString).range(of: "€4 200").location
        let factFont = try XCTUnwrap(drawn.attribute(.font, at: factStart, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(factFont.fontDescriptor.symbolicTraits.contains(.bold), "the fact is set heavier")
        let wordFont = try XCTUnwrap(drawn.attribute(.font, at: factStart - 3, effectiveRange: nil) as? NSFont)
        XCTAssertFalse(wordFont.fontDescriptor.symbolicTraits.contains(.bold), "the words around it are not")
        XCTAssertTrue(fields.contains { $0.stringValue == "до «Скільки?» · нотатки" })
        let dot = try XCTUnwrap(Self.views(in: view).first { $0.layer?.cornerRadius == 3.5 })
        XCTAssertEqual(dot.layer?.borderWidth, 1.5, "a guess gets a ring")
    }

    func testARowThatNamesItsQuestionWinsOverTheNewestQuestionOnTheCall() throws {
        let rows = [
            row(.unansweredQuestion, "Перше питання?", source: "Оля"),
            AssistantPanelRow(kind: .answerStatement, text: "Так, €4 200", source: "нотатки", isGuess: false, question: "Перше питання?"),
            row(.unansweredQuestion, "Друге питання?", source: "Оля"),
        ]
        let ribbon = try XCTUnwrap(NotchRibbonModel.ribbon(from: rows))
        XCTAssertEqual(ribbon.question, "Перше питання?")
    }

    func testAGlossedQuestionShowsItsGlossUnderTheLine() throws {
        let rows = [
            row(.topic, "Launch"),
            AssistantPanelRow(kind: .unansweredQuestion, text: "When do we launch?", source: "Maya 00:12", isGuess: false,
                              anchorSegmentID: "s2", gloss: "Коли запускаємось?"),
        ]
        let ribbon = try XCTUnwrap(NotchRibbonModel.ribbon(from: rows))
        XCTAssertEqual(ribbon.tone, .hint)
        XCTAssertEqual(ribbon.secondary, "Коли запускаємось?")
    }

    private static func views(in view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { views(in: $0) }
    }

    private static func textFields(in view: NSView) -> [NSTextField] {
        views(in: view).compactMap { $0 as? NSTextField }
    }
}
