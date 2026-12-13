import XCTest
@testable import AEDWhisper

/// Where the lit notch goes on machines and screens that are not this one.
/// Measured on the built-in display of a 16" MacBook Pro, macOS 26.5:
/// frame 1728 x 1117, safeAreaInsets.top 32, notch gap 185.
final class OverlayNotchGeometryTests: XCTestCase {

    private let scale: CGFloat = 2
    private let notchedScreen = CGRect(x: 0, y: 0, width: 1728, height: 1117)

    private func measuredNotch() -> (CGRect, CGRect) {
        (CGRect(x: 0, y: 1085, width: 771, height: 32),
         CGRect(x: 956, y: 1085, width: 772, height: 32))
    }

    func testMeasuredHardwareNotchIsUsedExactly() {
        let (left, right) = measuredNotch()
        let geometry = OverlayMath.resolveAperture(
            screenFrame: notchedScreen,
            safeAreaInsets: NSEdgeInsets(top: 32, left: 0, bottom: 0, right: 0),
            auxiliaryTopLeftArea: left,
            auxiliaryTopRightArea: right,
            backingScaleFactor: scale
        )
        XCTAssertTrue(geometry.hasPhysicalNotch)
        XCTAssertEqual(geometry.aperture.width, 185, accuracy: 0.5)
        XCTAssertEqual(geometry.aperture.height, 32, accuracy: 0.5)
        XCTAssertEqual(geometry.aperture.midX, notchedScreen.midX, accuracy: 1)
    }

    func testPhysicalNotchStaysSelectedWhenPointerMovesToExternalScreen() {
        XCTAssertEqual(
            OverlayMath.preferredScreenIndex(notched: [true, false], builtIn: [true, false], pointerIndex: 1, mainIndex: 1),
            0
        )
        XCTAssertEqual(
            OverlayMath.preferredScreenIndex(notched: [false, false], builtIn: [false, false], pointerIndex: 1, mainIndex: 0),
            1
        )
    }

    func testBuiltInScreenWinsWhenNotchMetadataTemporarilyDisappears() {
        XCTAssertEqual(
            OverlayMath.preferredScreenIndex(
                notched: [false, false], builtIn: [true, false], pointerIndex: 1, mainIndex: 1
            ),
            0
        )
    }

    /// AppKit documents the auxiliary strips as the *unobscured* areas beside
    /// the notch, so a full-screen app empties them on a Mac that plainly has
    /// one. Falling through to the notchless layout there is what made the lit
    /// notch change shape and place on the same machine.
    func testFullScreenKeepsTheNotchWhenTheStripsGoQuiet() {
        let withStrips = OverlayMath.resolveAperture(
            screenFrame: notchedScreen,
            safeAreaInsets: NSEdgeInsets(top: 32, left: 0, bottom: 0, right: 0),
            auxiliaryTopLeftArea: measuredNotch().0,
            auxiliaryTopRightArea: measuredNotch().1,
            backingScaleFactor: scale
        )
        let stripsGone = OverlayMath.resolveAperture(
            screenFrame: notchedScreen,
            safeAreaInsets: NSEdgeInsets(top: 32, left: 0, bottom: 0, right: 0),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            backingScaleFactor: scale,
            rememberedApertureWidth: withStrips.aperture.width
        )
        XCTAssertTrue(stripsGone.hasPhysicalNotch)
        // The reconstruction centres on the screen while the hardware rects are
        // whole numbers, so it can land half a point off. Same notch.
        XCTAssertEqual(stripsGone.aperture.width, withStrips.aperture.width, accuracy: 0.01)
        XCTAssertEqual(stripsGone.aperture.height, withStrips.aperture.height, accuracy: 0.01)
        XCTAssertEqual(stripsGone.aperture.midX, withStrips.aperture.midX, accuracy: 1)
        XCTAssertEqual(stripsGone.aperture.minY, withStrips.aperture.minY, accuracy: 0.01)
        XCTAssertEqual(stripsGone.panelFrame.width, withStrips.panelFrame.width, accuracy: 0.01)
        XCTAssertEqual(stripsGone.panelFrame.height, withStrips.panelFrame.height, accuracy: 0.01)
        XCTAssertEqual(stripsGone.panelFrame.midX, withStrips.panelFrame.midX, accuracy: 1)
    }

    /// Even with nothing remembered, a top inset is proof enough of a notch.
    func testTopInsetAloneIsEnoughToKnowThereIsANotch() {
        let geometry = OverlayMath.resolveAperture(
            screenFrame: notchedScreen,
            safeAreaInsets: NSEdgeInsets(top: 32, left: 0, bottom: 0, right: 0),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            backingScaleFactor: scale
        )
        XCTAssertTrue(geometry.hasPhysicalNotch)
        XCTAssertEqual(geometry.aperture.height, 32, accuracy: 0.5)
        XCTAssertGreaterThan(geometry.aperture.width, 150)
    }

    func testPanelRemembersANotchSeenOnlyThroughTopInset() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperType/OverlayController.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private func positionPanel()"))
        let end = try XCTUnwrap(source.range(of: "private func renderCurrentState", range: start.upperBound..<source.endIndex))
        let body = source[start.lowerBound..<end.lowerBound]
        XCTAssertTrue(body.contains("if geometry.hasPhysicalNotch {"))
        XCTAssertFalse(body.contains("if screen.auxiliaryTopLeftArea != nil, geometry.hasPhysicalNotch"))
    }

    func testPanelMeasuresTheScreenBeforeFirstDictation() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperType/OverlayController.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "init(\n        onFullScreenBurst:"))
        let end = try XCTUnwrap(source.range(of: "func show(state:", range: start.upperBound..<source.endIndex))
        let body = source[start.lowerBound..<end.lowerBound]
        XCTAssertTrue(body.contains("buildPanel()\n        positionPanel()"))
    }

    /// The bug this fixes: a full-screen app can empty the strips *and* leave
    /// `safeAreaInsets.top` reading zero at the same time - not just the
    /// strips going quiet. Width alone cannot rescue that: `apertureHeight`
    /// stayed 0 and the renderer draws nothing when it does
    /// (`drawNativeNotchBody` returns early on `apertureHeight <= 0`). A
    /// screen this code has already measured a notch on must keep drawing one
    /// instead of collapsing.
    func testStripsAndInsetBothGoneKeepsTheRememberedHeightAndWidth() {
        let (left, right) = measuredNotch()
        let measured = OverlayMath.resolveAperture(
            screenFrame: notchedScreen,
            safeAreaInsets: NSEdgeInsets(top: 32, left: 0, bottom: 0, right: 0),
            auxiliaryTopLeftArea: left,
            auxiliaryTopRightArea: right,
            backingScaleFactor: scale
        )
        let nothingLeftToMeasureFrom = OverlayMath.resolveAperture(
            screenFrame: notchedScreen,
            safeAreaInsets: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            backingScaleFactor: scale,
            rememberedApertureWidth: measured.aperture.width,
            rememberedApertureHeight: measured.aperture.height
        )
        XCTAssertTrue(nothingLeftToMeasureFrom.hasPhysicalNotch)
        XCTAssertEqual(nothingLeftToMeasureFrom.aperture.height, measured.aperture.height, accuracy: 0.01)
        XCTAssertEqual(nothingLeftToMeasureFrom.aperture.width, measured.aperture.width, accuracy: 0.01)
        // The seam `renderCurrentState` reads: `apertureGeometry?.aperture.height`.
        // It must never be zero when a notch is known to be there.
        XCTAssertGreaterThan(nothingLeftToMeasureFrom.aperture.height, 0)
    }

    /// With nothing ever measured on this screen and no inset to fall back
    /// on, `resolveAperture` cannot tell this apart from a genuinely
    /// notchless external display - both hand it the same inputs (no strips,
    /// zero inset, no remembered value), and an external display hits this
    /// exact branch on every single call, forever. Inventing a notch shape
    /// here would mean an external monitor acquiring one it never had, which
    /// is the one thing this fix must not do. So this stays the existing
    /// notchless layout: no cutout, but the panel is still real and the style
    /// animation still paints (see `renderCurrentFrame`'s unconditional
    /// non-refining draw), so this is not the silent failure being fixed -
    /// that only happened to a screen with a real, previously-seen notch.
    func testNeverMeasuredWithNoInsetStaysNotchlessRatherThanGuessing() {
        let geometry = OverlayMath.resolveAperture(
            screenFrame: notchedScreen,
            safeAreaInsets: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            backingScaleFactor: scale,
            rememberedApertureWidth: nil,
            rememberedApertureHeight: nil
        )
        XCTAssertFalse(geometry.hasPhysicalNotch)
        XCTAssertEqual(geometry.aperture.height, 0)
    }

    /// A remembered value is scoped by the caller to the exact screen it was
    /// measured on (`OverlayMath.screenKey`), so it can never leak onto a
    /// different screen's lookup. Two screens that differ in name or size get
    /// different keys, which is what keeps `rememberedApertureHeights[key]`
    /// from ever finding a different screen's entry - the input this test
    /// passes for the second, no-history screen is `nil`, exactly as the
    /// dictionary lookup would produce for a key it has never seen.
    func testScreenKeyDistinguishesDifferentScreensSoNoValueCrossesOver() {
        let builtIn = OverlayMath.screenKey(localizedName: "Built-in Display", width: 1728, height: 1117)
        let external = OverlayMath.screenKey(localizedName: "External Display", width: 2560, height: 1440)
        let sameBuiltInAgain = OverlayMath.screenKey(localizedName: "Built-in Display", width: 1728, height: 1117)
        XCTAssertNotEqual(builtIn, external)
        XCTAssertEqual(builtIn, sameBuiltInAgain)

        // The external screen's own key was never populated, so its lookup is
        // nil - and a nil remembered height must not invent a notch for it,
        // even though the notched built-in screen's key holds a real one.
        let externalGeometry = OverlayMath.resolveAperture(
            screenFrame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            safeAreaInsets: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            backingScaleFactor: 2,
            rememberedApertureWidth: nil,
            rememberedApertureHeight: nil
        )
        XCTAssertFalse(externalGeometry.hasPhysicalNotch)
        XCTAssertEqual(externalGeometry.aperture.height, 0)
    }

    /// Whatever tier produced it, a geometry that claims to have a physical
    /// notch must never hand the renderer a zero height - that is exactly the
    /// seam (`renderCurrentState`'s `apertureHeight: apertureGeometry?.aperture.height ?? 0`)
    /// where a zero reads as "draw nothing" downstream.
    func testHasPhysicalNotchNeverCarriesAZeroHeightToTheRenderer() {
        let (left, right) = measuredNotch()
        let tierOne = OverlayMath.resolveAperture(
            screenFrame: notchedScreen,
            safeAreaInsets: NSEdgeInsets(top: 32, left: 0, bottom: 0, right: 0),
            auxiliaryTopLeftArea: left,
            auxiliaryTopRightArea: right,
            backingScaleFactor: scale
        )
        let tierTwo = OverlayMath.resolveAperture(
            screenFrame: notchedScreen,
            safeAreaInsets: NSEdgeInsets(top: 32, left: 0, bottom: 0, right: 0),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            backingScaleFactor: scale
        )
        let tierThree = OverlayMath.resolveAperture(
            screenFrame: notchedScreen,
            safeAreaInsets: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            backingScaleFactor: scale,
            rememberedApertureWidth: tierOne.aperture.width,
            rememberedApertureHeight: tierOne.aperture.height
        )
        for geometry in [tierOne, tierTwo, tierThree] {
            XCTAssertTrue(geometry.hasPhysicalNotch)
            XCTAssertGreaterThan(geometry.aperture.height, 0)
        }
    }

    /// An external monitor, a Mac mini, an older MacBook: no notch, no inset.
    /// The overlay becomes a lit bar at the top centre instead of a cutout, and
    /// it must still be a real panel with real size.
    func testNotchlessScreenGetsALitBarInstead() {
        for screen in [CGRect(x: 0, y: 0, width: 2560, height: 1440),
                       CGRect(x: 0, y: 0, width: 1440, height: 900),
                       CGRect(x: 0, y: 0, width: 3840, height: 2160)] {
            let geometry = OverlayMath.resolveAperture(
                screenFrame: screen,
                safeAreaInsets: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0),
                auxiliaryTopLeftArea: nil,
                auxiliaryTopRightArea: nil,
                backingScaleFactor: 2
            )
            XCTAssertFalse(geometry.hasPhysicalNotch, "\(screen)")
            XCTAssertEqual(geometry.aperture.height, 0, "\(screen)")
            XCTAssertEqual(geometry.aperture.midX, screen.midX, accuracy: 1, "\(screen)")
            // Wide enough to read as the same object as the real notch.
            XCTAssertGreaterThanOrEqual(geometry.aperture.width, 152, "\(screen)")
            XCTAssertLessThanOrEqual(geometry.aperture.width, 192, "\(screen)")
            XCTAssertGreaterThan(geometry.panelFrame.height, 100, "\(screen)")
            XCTAssertGreaterThan(geometry.panelFrame.width, geometry.aperture.width, "\(screen)")
            // Hangs from the top edge, so the light is where the notch would be.
            XCTAssertEqual(geometry.panelFrame.maxY, screen.maxY, accuracy: 1, "\(screen)")
        }
    }

    /// A gap too small to be a notch is not one. Some configurations report
    /// slivers beside a full-width menu bar.
    func testASliverIsNotANotch() {
        let geometry = OverlayMath.resolveAperture(
            screenFrame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            safeAreaInsets: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0),
            auxiliaryTopLeftArea: CGRect(x: 0, y: 1085, width: 860, height: 32),
            auxiliaryTopRightArea: CGRect(x: 880, y: 1085, width: 848, height: 32),
            backingScaleFactor: scale
        )
        XCTAssertFalse(geometry.hasPhysicalNotch)
    }
}
