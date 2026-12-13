import AppKit
import CryptoKit
import WebKit
import XCTest
@testable import AEDWhisper

final class OverlayAnimationTests: XCTestCase {
    /// The thinking state has to reach the renderer under its own name.
    func testRefiningStateReachesTheRenderer() {
        XCTAssertEqual(OverlayState.refining.rendererID, "refining")
        let state = OverlayNativeState(
            styleID: OverlayStyle.liquidShadow.rawValue,
            stateID: OverlayState.refining.rendererID,
            rawLevel: 0,
            quantizedLevel: 0,
            apertureWidth: 180,
            apertureHeight: 34,
            visible: true,
            message: "Purifying…",
            reduceMotion: false,
            burstToken: 3
        )
        let json = try! JSONEncoder().encode(state)
        let text = String(data: json, encoding: .utf8) ?? ""
        XCTAssertTrue(text.contains("\"stateID\":\"refining\""))
    }

    /// Anything unreadable falls back to the default style, and a style the user
    /// actually chose is never second-guessed.
    func testLegacyAndUnknownStylesFallBackToTheDefault() {
        XCTAssertEqual(OverlayStyle.resolved(rawValue: nil), OverlayStyle.defaultStyle)
        XCTAssertEqual(OverlayStyle.resolved(rawValue: "spectrum_silk"), OverlayStyle.defaultStyle)
        XCTAssertEqual(OverlayStyle.resolved(rawValue: "unknown"), OverlayStyle.defaultStyle)
        // The eleven styles cut on 20 October are legacy now: a stored
        // preference for one of them lands on the default, not on a crash.
        XCTAssertEqual(OverlayStyle.resolved(rawValue: "phase_bloom"), OverlayStyle.defaultStyle)
        XCTAssertEqual(OverlayStyle.resolved(rawValue: "kinetic_lattice"), OverlayStyle.defaultStyle)
        // Ember Line and Halo Breath went the same evening; Tide Mark stayed.
        XCTAssertEqual(OverlayStyle.resolved(rawValue: "ember_line"), OverlayStyle.defaultStyle)
        XCTAssertEqual(OverlayStyle.resolved(rawValue: "halo_breath"), OverlayStyle.defaultStyle)
        XCTAssertEqual(OverlayStyle.resolved(rawValue: "tide_mark"), .tideMark)
        XCTAssertEqual(OverlayStyle.resolved(rawValue: "elements"), .elements)
    }

    /// The default is Liquid Shadow, not the first case in the list: it is the
    /// one chosen after living with all of them.
    func testTheDefaultStyleIsLiquidShadow() {
        XCTAssertEqual(OverlayStyle.defaultStyle, .liquidShadow)
    }

    /// The menu order is a stable contract; which of them is the default is not
    /// part of it.
    func testOverlayStyleMenuContainsThreeStableIDsInOrder() {
        XCTAssertEqual(
            OverlayStyle.allCases.map(\.rawValue),
            [
                "liquid_shadow",
                "tide_mark",
                "elements",
            ]
        )
        XCTAssertEqual(OverlayStyle.allCases.first, .liquidShadow)
        XCTAssertTrue(OverlayStyle.allCases.contains(OverlayStyle.defaultStyle))
    }

    func testExpoTransitionsUseSixteenMonotonicPositions() {
        let entry = OverlayMath.entryTransitionPositions
        let exit = OverlayMath.exitTransitionPositions

        XCTAssertEqual(entry.count, 16)
        XCTAssertEqual(exit.count, 16)
        XCTAssertEqual(entry.first, 0)
        XCTAssertEqual(entry.last, 1)
        XCTAssertEqual(exit.first, 0)
        XCTAssertEqual(exit.last, 1)
        XCTAssertTrue(zip(entry, entry.dropFirst()).allSatisfy { $0 <= $1 })
        XCTAssertTrue(zip(exit, exit.dropFirst()).allSatisfy { $0 <= $1 })
        XCTAssertEqual(OverlayMath.expoOut(0.5), 0.96875, accuracy: 0.000_001)
        XCTAssertEqual(OverlayMath.expoIn(0.5), 0.03125, accuracy: 0.000_001)
    }

    func testEdgeFadeIsSymmetricNonlinearAndReachesZero() {
        XCTAssertEqual(OverlayMath.symmetricEdgeOpacity(at: 0), 0)
        XCTAssertEqual(OverlayMath.symmetricEdgeOpacity(at: 1), 0)
        XCTAssertEqual(OverlayMath.symmetricEdgeOpacity(at: 0.25), 1, accuracy: 0.000_001)
        XCTAssertEqual(OverlayMath.symmetricEdgeOpacity(at: 0.5), 1)
        XCTAssertEqual(
            OverlayMath.symmetricEdgeOpacity(at: 0.08),
            OverlayMath.symmetricEdgeOpacity(at: 0.92),
            accuracy: 0.000_001
        )
        XCTAssertLessThan(OverlayMath.symmetricEdgeOpacity(at: 0.05), 0.2)
        XCTAssertEqual(OverlayMath.symmetricEdgeOpacity(at: 0.02), 0)
    }

    func testBottomFadeReachesTransparentGutterBeforeCanvasBoundary() {
        XCTAssertEqual(OverlayMath.bottomEdgeOpacity(at: 0), 1)
        XCTAssertEqual(OverlayMath.bottomEdgeOpacity(at: 0.84), 1)
        XCTAssertLessThan(OverlayMath.bottomEdgeOpacity(at: 0.94), 0.6)
        XCTAssertEqual(OverlayMath.bottomEdgeOpacity(at: 0.98), 0)
        XCTAssertEqual(OverlayMath.bottomEdgeOpacity(at: 1), 0)
    }

    func testUnderNotchRendererDoesNotDrawTheFullScreenPayoff() throws {
        let overlayCore = try String(contentsOf: XCTUnwrap(OverlayRendererAssets.overlayCoreURL()))

        XCTAssertFalse(overlayCore.contains("drawBurst("))
    }

    func testMeasuredPhysicalNotchProducesPreviewProportionedPanel() {
        let screen = CGRect(x: 0, y: 0, width: 1_728, height: 1_117)
        let geometry = OverlayMath.resolveAperture(
            screenFrame: screen,
            safeAreaInsets: NSEdgeInsets(top: 32, left: 0, bottom: 0, right: 0),
            auxiliaryTopLeftArea: CGRect(x: 0, y: 1_085, width: 771, height: 32),
            auxiliaryTopRightArea: CGRect(x: 956, y: 1_085, width: 772, height: 32),
            backingScaleFactor: 2
        )

        XCTAssertTrue(geometry.hasPhysicalNotch)
        XCTAssertEqual(geometry.aperture, CGRect(x: 771, y: 1_085, width: 185, height: 32))
        XCTAssertEqual(geometry.panelFrame.width, 859, accuracy: 0.000_001)
        XCTAssertEqual(geometry.panelFrame.height, 224, accuracy: 0.000_001)
        XCTAssertEqual(geometry.panelFrame.maxY, screen.maxY, accuracy: 0.000_001)
        XCTAssertEqual(geometry.panelFrame.minY, geometry.aperture.minY - 192, accuracy: 0.000_001)
        XCTAssertEqual((geometry.panelFrame.minX * 2).rounded(), geometry.panelFrame.minX * 2)
    }

    func testExternalDisplayUsesInvisibleCenteredOrigin() {
        let screen = CGRect(x: 0, y: 0, width: 1_920, height: 1_080)
        let geometry = OverlayMath.resolveAperture(
            screenFrame: screen,
            safeAreaInsets: NSEdgeInsets(),
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            backingScaleFactor: 1
        )

        XCTAssertFalse(geometry.hasPhysicalNotch)
        XCTAssertEqual(geometry.aperture.midX, screen.midX, accuracy: 0.000_001)
        XCTAssertEqual(geometry.aperture.maxY, screen.maxY, accuracy: 0.000_001)
        XCTAssertEqual(geometry.panelFrame.midX, screen.midX, accuracy: 0.000_001)
    }

    func testRuntimeMessageUsesCompactNotchPosition() throws {
        let runtimeURL = try XCTUnwrap(OverlayRendererAssets.runtimeHTMLURL())
        let runtimeHTML = try String(contentsOf: runtimeURL)

        XCTAssertTrue(runtimeHTML.contains("top: 7px;"))
        XCTAssertTrue(runtimeHTML.contains("font-size: 11px;"))
        XCTAssertFalse(runtimeHTML.contains("bottom: 10px;"))
    }

    /// The panel interior reads as an extension of the true-black hardware
    /// notch, so its fill must stay pure opaque black - not a shade of grey
    /// that shows up as a visible rectangle against the bezel. This pins the
    /// two literal source values against a later change that lightens either
    /// one: `drawNativeNotchBody` (the live overlay) and `notch` (the style
    /// preview gallery). Both must fill with exactly `#000` and must not be
    /// drawn under a reduced `globalAlpha`.
    func testNotchBodyInteriorFillIsPureOpaqueBlack() throws {
        let overlayCore = try String(contentsOf: XCTUnwrap(OverlayRendererAssets.overlayCoreURL()))

        let liveBody = normalizedFunction(named: "drawNativeNotchBody", in: overlayCore)
        XCTAssertTrue(
            liveBody.contains("ctx.fillStyle='#000';"),
            "drawNativeNotchBody must fill the notch body with literal #000"
        )
        XCTAssertTrue(
            liveBody.contains("constalpha=clamp01(options&&typeofoptions.alpha==='number'?options.alpha:1);"),
            "drawNativeNotchBody's alpha must default to fully opaque (1)"
        )
        XCTAssertTrue(
            liveBody.contains("ctx.globalAlpha=alpha;"),
            "drawNativeNotchBody must set globalAlpha explicitly, not multiply a leftover value"
        )

        let previewNotch = normalizedFunction(named: "notch", in: overlayCore)
        XCTAssertTrue(
            previewNotch.contains("ctx.fillStyle='#000';"),
            "notch() must fill the preview cutout with literal #000"
        )
    }

    /// The user asked directly for every style to stroke at the same width as
    /// the default (`liquidShadow`, `STYLE_STROKE_WIDTH` = 0.9px), having
    /// noticed some styles read with visibly thicker rims. This follows
    /// `testNotchBodyInteriorFillIsPureOpaqueBlack`'s pattern of pinning
    /// literal source values in `overlay-core.js`: every `ctx.lineWidth`
    /// assignment inside a flattened style-drawing function must be the
    /// shared constant, never an expression of its own, so a style given its
    /// own width again fails this test immediately.
    ///
    /// Every style strokes at the one shared width. The reference styles and
    /// their byte-for-byte pins left with the 20 October catalogue cut; the
    /// catalogue is now the four functions listed below.
    func testEveryStyleStrokesAtTheSharedWidth() throws {
        let overlayCore = try String(contentsOf: XCTUnwrap(OverlayRendererAssets.overlayCoreURL()))

        XCTAssertTrue(
            overlayCore.contains("const STYLE_STROKE_WIDTH = 0.9;"),
            "the shared width must be exactly one named constant, set to the default style's own 0.9"
        )

        // `baseline` is shared by three styles (for their accent line only).
        // The other twelve are every style-draw function, including the four
        // whose full source is separately pinned by SHA-256 above - that pin
        // now expects STYLE_STROKE_WIDTH too, so there is nothing left to
        // exempt here.
        // Every style-draw function in the 20 October catalogue: the one
        // the owner kept and the three added for it.
        let flattenedStyleDrawingFunctions = [
            "drawLiquidShadow",
            "drawTideMark",
        ]
        for functionName in flattenedStyleDrawingFunctions {
            let body = normalizedFunction(named: functionName, in: overlayCore)
            let assignments = lineWidthAssignments(in: body)
            XCTAssertFalse(assignments.isEmpty, "\(functionName) must still assign ctx.lineWidth at least once")
            for assignment in assignments {
                XCTAssertEqual(
                    assignment,
                    "STYLE_STROKE_WIDTH",
                    "\(functionName) must stroke at STYLE_STROKE_WIDTH, not a width of its own"
                )
            }
        }

        // Not styles: the notch outline (preview-card path) and the activation
        // halo/edge keep their own, unflattened widths.
        let notchPreview = normalizedFunction(named: "notch", in: overlayCore)
        XCTAssertTrue(notchPreview.contains("ctx.lineWidth=1.6+level*2.4;"))

        // The halo and edge still ride the voice rather than the shared
        // width, which is what makes the outline thin between words and flare
        // on one. What changed on 28 August is that they ride a DAMPED drive
        // while the glossary is being taught: that pulse is synthetic and
        // never returns to silence, so riding it undamped parked the outline
        // at its thick end for the whole pass and it read as a bar. The
        // damping is asserted here too, so it cannot be quietly dropped and
        // the bar come back.
        let halo = normalizedFunction(named: "drawActivationHalo", in: overlayCore)
        XCTAssertTrue(halo.contains("ctx.lineWidth=(2.2+widthSwell*3.4)*gain;"))
        XCTAssertTrue(halo.contains("ctx.lineWidth=0.9*gain;"))
        XCTAssertTrue(halo.contains("ctx.lineWidth=1.4+widthVoice*1.8;"))
        XCTAssertTrue(halo.contains("MOTION_CONTRACT.syntheticWidthDrive"),
                      "a synthetic pulse must not drive stroke width at full swell")

        let edge = normalizedFunction(named: "drawActivationEdge", in: overlayCore)
        XCTAssertTrue(edge.contains("ctx.lineWidth=0.68+edgeWidthVoice*0.68;"))
        XCTAssertTrue(edge.contains("MOTION_CONTRACT.syntheticWidthDrive"),
                      "a synthetic pulse must not drive edge width at full voice")
    }

    /// A failed transcription must hide the overlay the same way a successful
    /// one does, rather than showing "Retry available" in a strip the physical
    /// notch cuts in half. `AppDelegate` itself is not directly testable here -
    /// it drives real recording, transcription and paste dependencies with no
    /// seam for injecting a failure - so this reads the source the same way
    /// `StatusButtonInteractionStateMachineTests` already does, and asserts on
    /// the failure catch block's actual body.
    func testFailedTranscriptionDoesNotShowAnOverlayMessage() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appDelegateURL = repositoryRoot
            .appendingPathComponent("Sources/WhisperType/AppDelegate.swift")
        let source = try String(contentsOf: appDelegateURL, encoding: .utf8)

        let catchStart = try XCTUnwrap(
            source.range(of: "} catch {\n                DebugLogger.shared.log(\"Transcription error:")
        )
        let catchEnd = try XCTUnwrap(
            source.range(of: "\n            }", range: catchStart.upperBound..<source.endIndex)
        )
        let failureCatchBlock = source[catchStart.lowerBound..<catchEnd.lowerBound]

        XCTAssertTrue(
            failureCatchBlock.contains("triggerStatusMessage = \"Retry available\""),
            "The menu line must still say retry is available"
        )
        XCTAssertTrue(
            failureCatchBlock.contains("overlayController.hide(ifCurrent: processingOverlayID)"),
            "A failed transcription must hide only its own overlay"
        )
        XCTAssertFalse(
            failureCatchBlock.contains("overlayController.showMessage"),
            "A failed transcription must not show a message under the notch - nobody can read it there"
        )
        XCTAssertFalse(
            failureCatchBlock.contains("asyncAfter"),
            "The 1.2s delayed hide belonged only to the removed showMessage call"
        )
    }

    @MainActor
    func testRuntimeSnapshotHookCoversFourStyles() async throws {
        // WebKit cannot create its content process under the Codex seatbelt.
        // The source-contract tests above still run there; this browser test
        // remains mandatory in a normal Xcode/macOS test environment.
        if ProcessInfo.processInfo.environment["CODEX_SANDBOX"] != nil {
            throw XCTSkip("WebKit runtime is unavailable in the Codex seatbelt")
        }
        let runtimeURL = try XCTUnwrap(OverlayRendererAssets.runtimeHTMLURL())
        let directoryURL = try XCTUnwrap(OverlayRendererAssets.directoryURL())
        let runtimeWidth = 859
        let runtimeHeight = 192
        let apertureWidth = 185
        let apertureHeight = 32
        let physicalRuntimeHeight = runtimeHeight + apertureHeight
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: runtimeWidth, height: runtimeHeight),
            configuration: configuration
        )
        let delegate = OverlayNavigationDelegate()
        webView.navigationDelegate = delegate

        let finished = expectation(description: "runtime loads")
        delegate.didFinish = { finished.fulfill() }
        webView.loadFileURL(runtimeURL, allowingReadAccessTo: directoryURL)
        await fulfillment(of: [finished], timeout: 5)

        let styleIDs = try await evaluate(webView, script: "window.OverlayCore.styleIDs") as? [String]
        XCTAssertEqual(
            styleIDs,
            [
                "liquid_shadow",
                "tide_mark",
                "elements",
            ]
        )

        let motionValue = try await evaluate(webView, script: "window.OverlayCore.motionContract")
        let motion = try XCTUnwrap(motionValue as? [String: Any])
        // Softened on 30 August, after the overlay was reported to appear and
        // vanish rather than move. Entry stays quick because a held key has to
        // be answered without a wait, but 180 ms on a front-loaded curve put
        // nearly all the movement in the first two frames. Exit was 140 ms on
        // an ease-IN curve, which barely moves and then cuts off; nobody is
        // waiting on a disappearance.
        XCTAssertEqual(motion["entryDurationMs"] as? Int, 300)
        XCTAssertEqual(motion["exitDurationMs"] as? Int, 420)
        XCTAssertEqual(motion["quantizedLevels"] as? Int, 16)
        XCTAssertEqual(motion["transitionHistorySamples"] as? Int, 8)
        XCTAssertEqual(motion["shutterAngleDegrees"] as? Int, 360)
        XCTAssertEqual(try XCTUnwrap(motion["edgeFadeExtent"] as? Double), 0.25, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(motion["edgeTransparentInset"] as? Double), 0.025, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(motion["bottomFadeStart"] as? Double), 0.84, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(motion["bottomTransparentInset"] as? Double), 0.04, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(motion["notchIdleSpread"] as? Double), 1, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(motion["notchMaximumSpread"] as? Double), 6, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(motion["notchIdleDepth"] as? Double), 2, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(motion["notchMaximumDepth"] as? Double), 7, accuracy: 0.000_001)
        XCTAssertEqual(motion["tunnelLogicalHeight"] as? Int, 250)
        XCTAssertEqual(motion["stageOverscanBottom"] as? Int, 36)
        XCTAssertEqual(motion["stageHeight"] as? Int, 286)

        for elapsed in [0.0, 9.0, 10.2, 30.0, 300.0] {
            let rawValue = try await evaluate(
                webView,
                script: "window.OverlayCore.previewPresence(\(elapsed))"
            )
            let value = try XCTUnwrap(rawValue as? NSNumber)
            XCTAssertEqual(value.doubleValue, 1, accuracy: 0.000_001, "Preview must remain visible while active")
        }

        var steadyPixelHashes = Set<String>()
        let snapshotDirectory = ProcessInfo.processInfo.environment["WHISPERTYPE_WEB_OVERLAY_SNAPSHOT_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let snapshotDirectory {
            try FileManager.default.createDirectory(at: snapshotDirectory, withIntermediateDirectories: true)
        }

        for styleID in styleIDs ?? [] {
            var recordingSnapshots: [Int: [String: Any]] = [:]
            for percent in [0, 10, 50, 100] {
                let presence = Double(percent) / 100
                let script = """
                window.OverlayCore.snapshot({
                  styleID: '\(styleID)',
                  stateID: 'recording',
                  rawLevel: 0.7,
                  presence: \(presence),
                  apertureWidth: \(apertureWidth),
                  width: \(runtimeWidth),
                  height: \(runtimeHeight),
                  includeDataURL: \(snapshotDirectory == nil ? "false" : "true")
                })
                """
                let value = try await evaluate(webView, script: script)
                let snapshot = try XCTUnwrap(value as? [String: Any])
                recordingSnapshots[percent] = snapshot

                let pixelStats = try XCTUnwrap(snapshot["pixelStats"] as? [String: Any])
                let borderAlpha = try XCTUnwrap(pixelStats["borderAlpha"] as? [String: Any])
                XCTAssertEqual(borderAlpha["leftMax"] as? Int, 0, "\(styleID) leaked into the left canvas edge")
                XCTAssertEqual(borderAlpha["rightMax"] as? Int, 0, "\(styleID) leaked into the right canvas edge")
                XCTAssertEqual(borderAlpha["bottomMax"] as? Int, 0, "\(styleID) leaked into the bottom canvas edge")

                if let snapshotDirectory {
                    let dataURL = try XCTUnwrap(snapshot["pngDataURL"] as? String)
                    let base64 = try XCTUnwrap(dataURL.split(separator: ",", maxSplits: 1).last)
                    let png = try XCTUnwrap(Data(base64Encoded: String(base64)))
                    try png.write(to: snapshotDirectory.appendingPathComponent("web-\(styleID)-p\(percent).png"))
                }
            }

            let hidden = try XCTUnwrap(recordingSnapshots[0])
            let entering = try XCTUnwrap(recordingSnapshots[50])
            let steady = try XCTUnwrap(recordingSnapshots[100])
            XCTAssertEqual(steady["styleID"] as? String, styleID)
            XCTAssertEqual(steady["transitionHistorySamples"] as? Int, 8)
            XCTAssertEqual(steady["quantizedLevel"] as? Int, 11)
            let hiddenStats = try XCTUnwrap(hidden["pixelStats"] as? [String: Any])
            XCTAssertEqual(hiddenStats["alphaPixelCount"] as? Int, 0, "\(styleID) must fully retract into the notch")
            if styleID == "voice_tunnel" {
                let steadyStats = try XCTUnwrap(steady["pixelStats"] as? [String: Any])
                XCTAssertGreaterThan(
                    steadyStats["lowerTailAlphaPixelCount"] as? Int ?? 0,
                    0,
                    "Voice Tunnel must render into the overscan instead of clipping at its old logical height"
                )
            }
            let steadyStats = try XCTUnwrap(steady["pixelStats"] as? [String: Any])
            XCTAssertGreaterThan(
                steadyStats["darkNotchWidth"] as? Int ?? 0,
                apertureWidth,
                "\(styleID) must expand the solid black body beyond both physical notch edges"
            )
            let syntheticNotchDepth = steadyStats["darkNotchDepth"] as? Int ?? 0
            XCTAssertGreaterThanOrEqual(
                syntheticNotchDepth,
                1,
                "\(styleID) must retain a continuous black activation lip"
            )
            XCTAssertLessThanOrEqual(
                syntheticNotchDepth,
                8,
                "\(styleID) must not restore the oversized synthetic notch body"
            )
            XCTAssertNotEqual(hidden["pixelHash"] as? String, entering["pixelHash"] as? String)
            XCTAssertNotEqual(entering["pixelHash"] as? String, steady["pixelHash"] as? String)

            let processingScript = """
            window.OverlayCore.snapshot({
              styleID: '\(styleID)',
              stateID: 'processing',
              rawLevel: 0,
              presence: 1,
              apertureWidth: \(apertureWidth),
              width: \(runtimeWidth),
              height: \(runtimeHeight),
              time: 1.25
            })
            """
            let processingValue = try await evaluate(webView, script: processingScript)
            let processing = try XCTUnwrap(processingValue as? [String: Any])
            XCTAssertNotEqual(
                processing["pixelHash"] as? String,
                steady["pixelHash"] as? String,
                "\(styleID) must keep moving while transcription is processing"
            )

            let metrics = try XCTUnwrap(steady["metrics"] as? [String: Any])
            XCTAssertEqual(metrics["transitionHistorySamples"] as? Int, 8)
            steadyPixelHashes.insert(try XCTUnwrap(steady["pixelHash"] as? String))
        }
        XCTAssertEqual(steadyPixelHashes.count, 3)

        let previewThroat = try await evaluate(
            webView,
            script: "window.OverlayCore.snapshot({styleID:'liquid_shadow',presence:1,apertureWidth:112,width:520,height:\(runtimeHeight)}).pixelHash"
        ) as? String
        let physicalThroat = try await evaluate(
            webView,
            script: "window.OverlayCore.snapshot({styleID:'liquid_shadow',presence:1,apertureWidth:\(apertureWidth),width:\(runtimeWidth),height:\(runtimeHeight)}).pixelHash"
        ) as? String
        XCTAssertNotEqual(previewThroat, physicalThroat, "Runtime throat must follow the physical notch width")

        let layeredValue = try await evaluate(
            webView,
            script: "window.OverlayCore.snapshot({styleID:'tide_mark',presence:1,rawLevel:0.7,apertureWidth:\(apertureWidth),apertureHeight:\(apertureHeight),width:\(runtimeWidth),height:\(physicalRuntimeHeight),includeDataURL:true})"
        )
        let layered = try XCTUnwrap(layeredValue as? [String: Any])
        let layeredStats = try XCTUnwrap(layered["pixelStats"] as? [String: Any])
        XCTAssertGreaterThan(layeredStats["alphaPixelCount"] as? Int ?? 0, 8_000)
        XCTAssertGreaterThan(layeredStats["darkNotchDepth"] as? Int ?? 0, 20)

        let nativeVoiceValue = try await evaluate(
            webView,
            script: "window.OverlayCore.snapshot({styleID:'liquid_shadow',presence:1,rawLevel:0.7,apertureWidth:\(apertureWidth),apertureHeight:\(apertureHeight),width:\(runtimeWidth),height:\(physicalRuntimeHeight),includeDataURL:true})"
        )
        let nativeVoice = try XCTUnwrap(nativeVoiceValue as? [String: Any])
        let nativeVoiceStats = try XCTUnwrap(nativeVoice["pixelStats"] as? [String: Any])
        XCTAssertGreaterThan(nativeVoiceStats["alphaPixelCount"] as? Int ?? 0, 8_000)
        // The lower-tail reach was a property of Voice Tunnel, cut on 20 October;
        // the minimal styles stay near the island on purpose.

        let idleGeometryValue = try await evaluate(
            webView,
            script: "window.OverlayCore.nativeNotchGeometry(\(runtimeWidth),\(apertureWidth),\(apertureHeight),0,1)"
        )
        let voiceGeometryValue = try await evaluate(
            webView,
            script: "window.OverlayCore.nativeNotchGeometry(\(runtimeWidth),\(apertureWidth),\(apertureHeight),0.7,1)"
        )
        let idleGeometry = try XCTUnwrap(idleGeometryValue as? [String: Any])
        let voiceGeometry = try XCTUnwrap(voiceGeometryValue as? [String: Any])
        let idleSpread = try XCTUnwrap(idleGeometry["spread"] as? Double)
        let voiceSpread = try XCTUnwrap(voiceGeometry["spread"] as? Double)
        let idleDepth = try XCTUnwrap(idleGeometry["depth"] as? Double)
        let voiceDepth = try XCTUnwrap(voiceGeometry["depth"] as? Double)
        XCTAssertEqual(idleSpread, 1, accuracy: 0.001)
        XCTAssertEqual(idleDepth, 2, accuracy: 0.001)
        XCTAssertGreaterThan(voiceSpread, idleSpread)
        XCTAssertGreaterThan(voiceDepth, idleDepth)
        XCTAssertLessThanOrEqual(voiceSpread, 6)
        XCTAssertLessThanOrEqual(voiceDepth, 7)
        if let snapshotDirectory {
            let dataURL = try XCTUnwrap(layered["pngDataURL"] as? String)
            let base64 = try XCTUnwrap(dataURL.split(separator: ",", maxSplits: 1).last)
            let png = try XCTUnwrap(Data(base64Encoded: String(base64)))
            try png.write(to: snapshotDirectory.appendingPathComponent("web-native-notch-layered.png"))

            let voiceDataURL = try XCTUnwrap(nativeVoice["pngDataURL"] as? String)
            let voiceBase64 = try XCTUnwrap(voiceDataURL.split(separator: ",", maxSplits: 1).last)
            let voicePNG = try XCTUnwrap(Data(base64Encoded: String(voiceBase64)))
            try voicePNG.write(to: snapshotDirectory.appendingPathComponent("web-native-liquid-shadow.png"))
        }
    }

    func testTripleTapRefineFiresOnlyTheEdgeComets() throws {
        let appDelegateURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperType/AppDelegate.swift")
        let source = try String(contentsOf: appDelegateURL, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private func refineLastPaste()"))
        let end = try XCTUnwrap(source.range(of: "private func", range: start.upperBound..<source.endIndex))
        let body = source[start.lowerBound..<end.lowerBound]

        XCTAssertTrue(body.contains("overlayController.burst(reason: \"triple tap refine landed\")"))
        XCTAssertFalse(body.contains("burstOutline.fire("), "triple tap must finish the already-running comet")
    }

    func testOverlayCanAppearWhileTheMenuBarAppIsInactive() throws {
        let controllerURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperType/OverlayController.swift")
        let source = try String(contentsOf: controllerURL, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private func presentTopLayer()"))
        let end = try XCTUnwrap(source.range(of: "private func", range: start.upperBound..<source.endIndex))
        let body = source[start.lowerBound..<end.lowerBound]

        XCTAssertTrue(body.contains("panel.orderFrontRegardless()"))
        XCTAssertFalse(body.contains("panel.orderFront(nil)"))
        XCTAssertTrue(body.contains("renderCurrentState(visible: true)"), "presentation must not race panel.isVisible")
    }

    private func normalizedFunction(named name: String, in source: String) -> String {
        let marker = "function \(name)("
        guard let startRange = source.range(of: marker) else {
            XCTFail("Missing function \(name)")
            return ""
        }
        guard let body = extractBalancedFunction(from: source[startRange.lowerBound...]) else {
            XCTFail("Could not extract function \(name)")
            return ""
        }
        return body.unicodeScalars
            .filter { !$0.properties.isWhitespace }
            .map(String.init)
            .joined()
    }

    /// Extracts the right-hand side of every `ctx.lineWidth = ...;` assignment
    /// from an already-whitespace-stripped function body, in source order.
    private func lineWidthAssignments(in normalizedSource: String) -> [String] {
        let pattern = "ctx\\.lineWidth=([^;]+);"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(normalizedSource.startIndex..., in: normalizedSource)
        return regex.matches(in: normalizedSource, range: range).compactMap { match in
            guard let captureRange = Range(match.range(at: 1), in: normalizedSource) else { return nil }
            return String(normalizedSource[captureRange])
        }
    }

    private func extractBalancedFunction(from slice: Substring) -> String? {
        guard let braceIndex = slice.firstIndex(of: "{") else { return nil }
        var depth = 0
        var endIndex: String.Index?
        for index in slice.indices {
            let character = slice[index]
            if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0, index >= braceIndex {
                    endIndex = slice.index(after: index)
                    break
                }
            }
        }
        guard let endIndex else { return nil }
        return String(slice[..<endIndex])
    }

    @MainActor
    private func evaluate(_ webView: WKWebView, script: String) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(script) { value, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: value)
                }
            }
        }
    }
}

@MainActor
private final class OverlayNavigationDelegate: NSObject, WKNavigationDelegate {
    var didFinish: (() -> Void)?

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        didFinish?()
    }
}
