import AppKit
import XCTest
@testable import AEDWhisper

/// Renders the real ribbon panel (not a mockup) to PNGs for the owner's
/// eyes: an answer, a hint and the summary, in the panel's own glass and
/// type. Opt-in: `TINYVOICE_PROBE=1`, files land in `TINYVOICE_PROBE_OUT`.
/// The panel is presented for one frame under the notch and hidden again.
final class NotchRibbonVisualProbeTests: XCTestCase {
    @MainActor
    func testRenderTheRibbonStatesToPNG() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TINYVOICE_PROBE"] == "1")
        let out = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TINYVOICE_PROBE_OUT"] ?? NSTemporaryDirectory() + "tinyvoice-ribbon")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let controller = NotchAssistantPanelController()
        let states: [(String, NotchRibbon)] = [
            ("answer", NotchRibbon(tone: .answer, primary: "€4 200, рахунок 12.09. Домовились на €4 000 + 5% за терміни.", secondary: "нотатки 12.09 · мітинг з Олею 3.10", question: "Скільки коштував редизайн?")),
            ("hint", NotchRibbon(tone: .hint, primary: "Він сказав «до п'ятниці», минулого разу ти казав «до середи»", secondary: "Запуск Pack 44 - п'ятниця · Оля: шрифти до середи · відкрито: хто пише копі")),
            ("summary", NotchRibbon(tone: .summary, primary: "Запуск Pack 44 - п'ятниця · Оля: шрифти до середи · відкрито: хто пише копі", secondary: nil)),
            ("guess", NotchRibbon(tone: .answer, primary: "Схоже, €4 200 - у нотатках цього нема, перевір", secondary: nil, question: "Скільки коштував редизайн?", isGuess: true)),
        ]
        for (name, ribbon) in states {
            controller.present(.ribbon(ribbon))
            let view = try XCTUnwrap(controller.contentViewForTesting)
            view.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: out.appendingPathComponent("ribbon-\(name).png"))
            print("ribbon probe: \(name) \(Int(view.bounds.width))x\(Int(view.bounds.height))")
        }
        // 31 October: the summary-ready card (F5) and the name hint (F4).
        let extras: [(String, NotchPanelState)] = [
            ("card", .card(NotchCard(meetingID: "meeting-2026-10-31-010203", tasks: 3, openQuestions: 2, language: .ukrainian))),
            ("name-hint", .nameHint(NotchNameHint(meetingID: "meeting-2026-10-31-010203", speakerID: "Speaker 2", profileID: "p", profileName: "Оля", score: 0.82, language: .ukrainian))),
        ]
        for (name, state) in extras {
            controller.present(state)
            let view = try XCTUnwrap(controller.contentViewForTesting)
            view.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: out.appendingPathComponent("ribbon-\(name).png"))
            print("ribbon probe: \(name) \(Int(view.bounds.width))x\(Int(view.bounds.height))")
        }
        controller.present(.hidden)
    }
}
