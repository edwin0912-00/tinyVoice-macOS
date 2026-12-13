import AppKit
import XCTest
@testable import AEDWhisper

/// 20 October: a style is a glow and a texture chosen separately. The pair
/// rides the native state only while the Elements style is selected, so a
/// switch back to a preset cannot leave a stale pair in the renderer, and
/// the Appearance tab draws one builder per element.
final class OverlayElementsTests: XCTestCase {
    func testTheOwnersPicksAreTheDefaults() {
        XCTAssertEqual(OverlayGlow.defaultGlow, .seam)
        XCTAssertEqual(OverlayTexture.defaultTexture, .none)
        XCTAssertEqual(OverlayGlow.resolved(rawValue: "nonsense"), .seam)
        XCTAssertEqual(OverlayTexture.resolved(rawValue: nil), .none)
        XCTAssertEqual(OverlayGlow.allCases.map(\.rawValue), ["none", "seam", "wash", "corners", "beam"])
        XCTAssertEqual(OverlayTexture.allCases.map(\.rawValue), ["none", "wave", "drops", "ticks", "grain"])
    }

    func testANativeStateWithoutAPairEncodesEmptyIDsNotAbsentKeys() throws {
        let state = OverlayNativeState(
            styleID: "liquid_shadow",
            stateID: "recording",
            rawLevel: 0.5,
            quantizedLevel: 8,
            apertureWidth: 185,
            apertureHeight: 32,
            visible: true,
            message: nil,
            reduceMotion: false,
            burstToken: 0
        )
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(state), encoding: .utf8))
        XCTAssertTrue(json.contains("\"glowID\":\"\""), json)
        XCTAssertTrue(json.contains("\"textureID\":\"\""), json)
        let decoded = try JSONDecoder().decode(OverlayNativeState.self, from: Data(json.utf8))
        XCTAssertEqual(decoded, state)
        // A payload from before the ids existed still decodes.
        let old = json.replacingOccurrences(of: "\"glowID\":\"\",", with: "").replacingOccurrences(of: "\"textureID\":\"\",", with: "")
        XCTAssertEqual(try JSONDecoder().decode(OverlayNativeState.self, from: Data(old.utf8)).glowID, "")
    }

    @MainActor
    func testAppearanceDrawsAGlowAndATextureBuilderOnce() {
        let appDelegate = AppDelegate()
        let titles = appDelegate.appearanceMenuItems().map(\.title)
        XCTAssertEqual(titles.filter { $0.hasPrefix("Glow: ") }.count, 1, "\(titles)")
        XCTAssertEqual(titles.filter { $0.hasPrefix("Texture: ") }.count, 1, "\(titles)")
        XCTAssertEqual(titles.first?.hasPrefix("Animation: "), true, "the style comes first, then its two elements")
        let glow = appDelegate.glowMenuItem()
        XCTAssertEqual(glow.submenu?.items.map(\.title), OverlayGlow.allCases.map(\.label))
        let texture = appDelegate.textureMenuItem()
        XCTAssertEqual(texture.submenu?.items.map(\.title), OverlayTexture.allCases.map(\.label))
    }
}
