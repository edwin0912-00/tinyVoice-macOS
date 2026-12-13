import XCTest
@testable import AEDWhisper

final class DictationModeTests: XCTestCase {

    /// The menu shows one ladder, so every rung must map to exactly one pair of
    /// underlying switches and back again.
    func testEveryRungRoundTripsThroughItsSwitches() {
        for mode in DictationMode.allCases {
            let restored = DictationMode.from(
                glossaryEnabled: mode.glossaryEnabled,
                modelEnabled: mode.modelEnabled,
                modelTier: mode.modelTier
            )
            XCTAssertEqual(restored, mode, "\(mode.label) did not survive the round trip")
        }
    }

    func testTheLadderGoesOffGlossaryQuickFull() {
        XCTAssertEqual(DictationMode.allCases.map(\.label),
                       ["Off", "Learning glossary", "Quick model", "Full model"])
    }

    /// The owner's instruction, verbatim: mark the glossary as recommended
    /// everywhere, and remove the rung with nothing. `.fast` stays in the enum
    /// so an old stored value still decodes; it just is not offered.
    func testPickersOfferEveryRungExceptOffAndRecommendExactlyTheGlossary() {
        XCTAssertEqual(DictationMode.selectable, [.fastCorrect, .fastCorrectModel, .fastCorrectModelFull])
        XCTAssertFalse(DictationMode.selectable.contains(.fast))
        XCTAssertEqual(DictationMode.allCases.filter(\.isRecommended), [.fastCorrect])
    }

    func testOnlyTheTopRungUsesTheFullModel() {
        XCTAssertEqual(DictationMode.fastCorrectModel.modelTier, .quick)
        XCTAssertEqual(DictationMode.fastCorrectModelFull.modelTier, .full)
        XCTAssertFalse(DictationMode.fastCorrect.modelEnabled)
        XCTAssertFalse(DictationMode.fast.glossaryEnabled)
    }
}
