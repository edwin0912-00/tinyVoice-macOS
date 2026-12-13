import WebKit
import XCTest
@testable import AEDWhisper

/// The notch animation "vanished again" on 9 September after a twelve-hour
/// run. The web renderer had three dead ends - a second web-process
/// termination, one failed navigation, one failed `evaluateJavaScript` -
/// each of which parked the overlay on the static fallback view until the
/// app was restarted, and none of which logged. These pin the new rule:
/// every failure reloads the page, within a budget, and the fallback is
/// only ever the interim.
@MainActor
final class OverlayWebRendererRecoveryTests: XCTestCase {

    func testASecondProcessTerminationStillReloadsTheRenderer() {
        let view = OverlayWebRendererView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        XCTAssertEqual(view.rendererLoadCountForTesting, 1, "the prewarm load")

        view.webViewWebContentProcessDidTerminate(WKWebView())
        view.webViewWebContentProcessDidTerminate(WKWebView())

        XCTAssertEqual(view.rendererLoadCountForTesting, 3, "every termination reloads, not only the first")
        XCTAssertTrue(view.isShowingFallbackForTesting, "the fallback covers the reload, it does not replace it")
    }

    func testReloadsAreBudgetedSoADyingPageCannotSpin() {
        let view = OverlayWebRendererView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))

        for _ in 0..<10 {
            view.webViewWebContentProcessDidTerminate(WKWebView())
        }

        XCTAssertEqual(view.rendererLoadCountForTesting, 1 + 6, "the prewarm plus six reloads per minute, then the fallback stays")
    }

    func testAFailedNavigationIsRetriedRatherThanParkedOnTheFallback() {
        let view = OverlayWebRendererView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        let error = NSError(domain: WKError.errorDomain, code: WKError.webContentProcessTerminated.rawValue)

        view.webView(WKWebView(), didFailProvisionalNavigation: nil, withError: error)

        XCTAssertEqual(view.rendererLoadCountForTesting, 2)
    }

    func testFinishedNavigationWithoutRuntimeRetries() {
        let view = OverlayWebRendererView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))

        view.rendererProbeCompleted(isReady: false, error: nil, forLoad: 1)

        XCTAssertEqual(view.rendererLoadCountForTesting, 2)
        XCTAssertTrue(view.isShowingFallbackForTesting)
    }

    func testMissingReadySignalTimesOutButStaleTimeoutCannotReloadAgain() {
        let view = OverlayWebRendererView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        view.apply(state: visibleState())

        view.rendererReadyTimedOut(forLoad: 1)
        XCTAssertEqual(view.rendererLoadCountForTesting, 2)
        view.rendererReadyTimedOut(forLoad: 1)
        XCTAssertEqual(view.rendererLoadCountForTesting, 2)
    }

    func testHiddenOverlayCancelsItsReadyWatchdogUntilVisibleAgain() {
        let view = OverlayWebRendererView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        let visible = visibleState()
        view.apply(state: visible)
        XCTAssertTrue(view.hasScheduledReadyTimeoutForTesting)

        let hidden = OverlayNativeState(
            styleID: visible.styleID,
            stateID: visible.stateID,
            rawLevel: visible.rawLevel,
            quantizedLevel: visible.quantizedLevel,
            apertureWidth: visible.apertureWidth,
            apertureHeight: visible.apertureHeight,
            visible: false,
            message: nil,
            reduceMotion: false,
            burstToken: 0
        )
        view.apply(state: hidden)
        XCTAssertFalse(view.hasScheduledReadyTimeoutForTesting)
        view.apply(state: visible)
        XCTAssertTrue(view.hasScheduledReadyTimeoutForTesting)
    }

    func testExhaustedReloadBudgetCanRecoverWithoutANewState() {
        let view = OverlayWebRendererView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        view.apply(state: visibleState())
        for _ in 0..<7 { view.webViewWebContentProcessDidTerminate(WKWebView()) }
        XCTAssertEqual(view.rendererLoadCountForTesting, 7)
        XCTAssertTrue(view.hasScheduledRetryForTesting)

        view.retryAfterBudget(at: Date().addingTimeInterval(61))

        XCTAssertEqual(view.rendererLoadCountForTesting, 8)
    }

    func testStaleApplyFailureCannotRestartANewerLoad() {
        let view = OverlayWebRendererView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        view.apply(state: visibleState())
        view.webViewWebContentProcessDidTerminate(WKWebView())
        XCTAssertEqual(view.rendererLoadCountForTesting, 2)

        let staleError = NSError(domain: WKError.errorDomain, code: WKError.webContentProcessTerminated.rawValue)
        view.rendererApplyCompleted(error: staleError, forLoad: 1)

        XCTAssertEqual(view.rendererLoadCountForTesting, 2)
    }

    func testCancelledNavigationDoesNotSpendReloadBudget() {
        let view = OverlayWebRendererView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        let cancelled = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)

        view.webView(WKWebView(), didFailProvisionalNavigation: nil, withError: cancelled)

        XCTAssertEqual(view.rendererLoadCountForTesting, 1)
    }

    func testFailureFromOldNavigationCannotRestartNewLoad() throws {
        let view = OverlayWebRendererView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        let otherView = WKWebView()
        let oldNavigation = try XCTUnwrap(otherView.loadHTMLString("<html></html>", baseURL: nil))
        let failure = NSError(domain: WKError.errorDomain, code: WKError.webContentProcessTerminated.rawValue)

        view.webView(WKWebView(), didFailProvisionalNavigation: oldNavigation, withError: failure)

        XCTAssertEqual(view.rendererLoadCountForTesting, 1)
    }

    func testReadinessCannotBypassTheCurrentNavigationProbe() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/WhisperType/OverlayWebRenderer.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        XCTAssertFalse(source.contains("contentController.add(WeakScriptMessageHandler"))
        XCTAssertFalse(source.contains("rendererBecameReady(via: \"overlayReady message\")"))
        XCTAssertTrue(source.contains("rendererProbeCompleted(isReady:"))
    }

    func testMissingRuntimeApplyRecoversWithoutAJavaScriptError() {
        let view = OverlayWebRendererView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        view.rendererApplyCompleted(isApplied: false, error: nil, forLoad: 1)
        XCTAssertEqual(view.rendererLoadCountForTesting, 2)
        XCTAssertTrue(view.isShowingFallbackForTesting)
    }

    func testMissingRuntimeFromStaleLoadCannotRestartCurrentRenderer() {
        let view = OverlayWebRendererView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        view.webViewWebContentProcessDidTerminate(WKWebView())
        view.rendererApplyCompleted(isApplied: false, error: nil, forLoad: 1)
        XCTAssertEqual(view.rendererLoadCountForTesting, 2)
    }

    func testVisibleFrozenNotchRecoversOnScreen() async throws {
        guard let output = ProcessInfo.processInfo.environment["NOTCH_SCREEN_PROBE"] else { throw XCTSkip("On-screen probe") }
        let screen = try XCTUnwrap(NSScreen.main)
        let rect = CGRect(x: screen.frame.midX - 300, y: screen.frame.maxY - 200, width: 600, height: 150)
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless,.nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.level = .statusBar
        panel.backgroundColor = .black
        let view = OverlayWebRendererView(frame: CGRect(origin: .zero, size: rect.size))
        panel.contentView = view
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        var recording = visibleState()
        recording = OverlayNativeState(styleID: recording.styleID, stateID: "recording", rawLevel: 0.7,
            quantizedLevel: 11, apertureWidth: 185, apertureHeight: 32, visible: true, message: nil, reduceMotion: false, burstToken: 0)
        view.apply(state: recording)
        try await Task.sleep(for: .seconds(1))
        let old = try XCTUnwrap(view.subviews.compactMap { $0 as? WKWebView }.first)
        // WindowServer presents this test panel even when XCTest's WK page
        // reports hidden. Inject the visible-but-frozen fault explicitly.
        _ = try await old.evaluateJavaScript("Object.defineProperty(document,'visibilityState',{get:()=>'visible'}); Object.defineProperty(document,'hidden',{get:()=>false}); true")
        let visibility = try await old.evaluateJavaScript("document.visibilityState") as? String
        XCTAssertEqual(visibility, "visible")
        func capture(_ name: String) throws {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            task.arguments = ["-x","-R", "\(Int(rect.minX)),\(Int(NSScreen.screens[0].frame.maxY - rect.maxY)),600,150", output + "/" + name + ".png"]
            try task.run(); task.waitUntilExit()
            XCTAssertEqual(task.terminationStatus, 0)
        }
        _ = try await old.evaluateJavaScript("cancelAnimationFrame(window.__overlayRuntime.frameHandle); true")
        try capture("frozen1")
        try await Task.sleep(for: .milliseconds(180))
        try capture("frozen2")
        try await Task.sleep(for: .seconds(3))
        XCTAssertGreaterThan(view.rendererLoadCountForTesting, 1)
        try capture("returned1")
        try await Task.sleep(for: .milliseconds(200))
        try capture("returned2")
        func pixels(_ name: String) throws -> Data {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: output + "/" + name + ".png"))
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: bytes))
            return Data(bytes: try XCTUnwrap(bitmap.bitmapData), count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        }
        XCTAssertEqual(try pixels("frozen1"), try pixels("frozen2"))
        XCTAssertNotEqual(try pixels("returned1"), try pixels("returned2"))
        // Keep this finite even if recovery regresses.
        old.evaluateJavaScript("{const end=performance.now()+9000;while(performance.now()<end){} }",
                               completionHandler: nil)
        try await Task.sleep(for: .seconds(5))
        let replacement = try XCTUnwrap(view.subviews.compactMap { $0 as? WKWebView }.first)
        XCTAssertFalse(old === replacement)
        try capture("unblocked1")
        try await Task.sleep(for: .milliseconds(200))
        try capture("unblocked2")
        XCTAssertNotEqual(try pixels("unblocked1"), try pixels("unblocked2"))
    }

    private func visibleState() -> OverlayNativeState {
        OverlayNativeState(
            styleID: OverlayStyle.defaultStyle.rawValue,
            stateID: OverlayState.processing.rendererID,
            rawLevel: 0.5,
            quantizedLevel: 8,
            apertureWidth: 185,
            apertureHeight: 32,
            visible: true,
            message: nil,
            reduceMotion: false,
            burstToken: 0
        )
    }
}
