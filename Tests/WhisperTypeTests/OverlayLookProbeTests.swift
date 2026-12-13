import WebKit
import XCTest
@testable import AEDWhisper

/// Renders every catalogue style as a short voice loop at the physical notch
/// size, frame by frame, through the renderer's own deterministic
/// `snapshot(config)` - no window, nothing on the owner's screen. The frames
/// become the animated previews the owner judges the styles by, composited
/// on a capture of his real notch strip. Opt-in: `TINYVOICE_LOOK=1`, frames
/// land in `TINYVOICE_LOOK_OUT`. `TINYVOICE_LOOK_ELEMENTS=1` renders every
/// glow and every texture element on its own instead (20 October: "розділи
/// текстуру і глоу частини як різні елементи взагалі").
final class OverlayLookProbeTests: XCTestCase {

    /// A speech-like envelope: a quiet lead-in, two phrases with syllable
    /// movement, a breath between them, and a tail. 3.6 s at 20 fps.
    static func voiceLevel(at t: Double) -> Double {
        func phrase(_ start: Double, _ end: Double, _ peak: Double) -> Double {
            guard t >= start, t <= end else { return 0 }
            let p = (t - start) / (end - start)
            let envelope = sin(Double.pi * p)
            let syllables = 0.72 + 0.28 * sin(t * 2 * Double.pi * 6.5)
            return peak * envelope * syllables
        }
        return max(0.04, max(phrase(0.35, 1.9, 0.92), phrase(2.25, 3.25, 0.78)))
    }

    static let fps = 20.0

    /// Loads the renderer page from the test bundle, or from `directory` when
    /// given (the benchmark runs an older copy of the renderer that way).
    @MainActor
    static func loadRuntime(directory: URL? = nil) async throws -> WKWebView {
        let directoryURL = try directory ?? XCTUnwrap(OverlayRendererAssets.directoryURL())
        let runtimeURL = try directory.map { $0.appendingPathComponent("runtime.html") } ?? XCTUnwrap(OverlayRendererAssets.runtimeHTMLURL())
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 859, height: 224), configuration: configuration)
        let delegate = LookNavigationDelegate()
        webView.navigationDelegate = delegate
        let finished = XCTestExpectation(description: "runtime loads")
        delegate.didFinish = { finished.fulfill() }
        webView.loadFileURL(runtimeURL, allowingReadAccessTo: directoryURL)
        let outcome = await XCTWaiter().fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(outcome, .completed)
        objc_setAssociatedObject(webView, &delegateKey, delegate, .OBJC_ASSOCIATION_RETAIN)
        return webView
    }

    @MainActor
    static func evaluate(_ script: String, in webView: WKWebView) async throws -> Any? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Any?, Error>) in
            webView.evaluateJavaScript(script) { value, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: value) }
            }
        }
    }

    @MainActor
    func testHiddenPagePaintsMovingPixelsWhenRAFIsSuspended() async throws {
        let web = try await Self.loadRuntime()
        _ = try await Self.evaluate("""
        Object.defineProperty(document, 'hidden', {get: () => true});
        window.requestAnimationFrame = () => 1;
        window.__overlayRuntime.applyNativeState({visible:true, stateID:'recording',
          styleID:'liquid_shadow', rawLevel:0.7, apertureWidth:185, apertureHeight:32});
        true
        """, in: web)
        func frame() async throws -> String {
            try await Task.sleep(for: .milliseconds(45))
            _ = try await Self.evaluate(OverlayWebRendererView.hiddenFrameScript + "\ntrue", in: web)
            return try await Self.evaluate("document.querySelector('canvas').toDataURL()", in: web) as! String
        }
        let first = try await frame()
        let second = try await frame()
        XCTAssertNotEqual(first, second)
        let count = try await Self.evaluate("window.__overlayRuntime.frameCount", in: web) as? Int
        XCTAssertEqual(count, 2)
    }

    /// Renders `frames` frames of the voice loop for one snapshot selector
    /// (`styleID:'x'` or `glowID:'x', textureID:'y'`) into `out/<prefix>-NNN.png`.
    @MainActor
    static func renderLoop(selector: String, prefix: String, frames: Int, into out: URL, webView: WKWebView) async throws {
        var smoothed = 0.0
        for frame in 0..<frames {
            let t = Double(frame) / fps
            let target = voiceLevel(at: t)
            // attack fast, release slower, like the live renderer
            smoothed += (target - smoothed) * (target > smoothed ? 0.55 : 0.18)
            let presence = min(1.0, t / 0.3)
            let script = """
            window.OverlayCore.snapshot({\(selector), stateID:'recording', rawLevel:\(smoothed), time:\(t), presence:\(presence), apertureWidth:185, apertureHeight:32, width:859, height:224, includeDataURL:true}).pngDataURL
            """
            let value = try await evaluate(script, in: webView)
            let dataURL = try XCTUnwrap(value as? String)
            let comma = try XCTUnwrap(dataURL.firstIndex(of: ","))
            let png = try XCTUnwrap(Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])))
            try png.write(to: out.appendingPathComponent(String(format: "%@-%03d.png", prefix, frame)))
        }
    }

    static func outputDirectory() throws -> URL {
        let out = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TINYVOICE_LOOK_OUT"] ?? NSTemporaryDirectory() + "tinyvoice-look")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        return out
    }

    @MainActor
    func testRenderVoiceLoopFramesForEveryStyle() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TINYVOICE_LOOK"] == "1")
        let out = try Self.outputDirectory()
        // TINYVOICE_LOOK_DIR renders a variant copy of the renderer instead.
        let directory = ProcessInfo.processInfo.environment["TINYVOICE_LOOK_DIR"].map { URL(fileURLWithPath: $0) }
        let webView = try await Self.loadRuntime(directory: directory)
        let frames = Int(3.6 * Self.fps)
        for style in OverlayStyle.allCases {
            try await Self.renderLoop(selector: "styleID:'\(style.rawValue)'", prefix: "look-\(style.rawValue)", frames: frames, into: out, webView: webView)
        }
        print("look frames: \(out.path) styles=\(OverlayStyle.allCases.count) frames=\(frames)")
    }

    /// Every glow on its own (texture none) and every texture on its own
    /// (glow none), 2.4 s each: the first phrase and the breath after it.
    @MainActor
    func testRenderVoiceLoopFramesForEveryElement() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TINYVOICE_LOOK_ELEMENTS"] == "1")
        let out = try Self.outputDirectory()
        let webView = try await Self.loadRuntime()
        let glowValue = try await Self.evaluate("window.OverlayCore.glowIDs", in: webView)
        let textureValue = try await Self.evaluate("window.OverlayCore.textureIDs", in: webView)
        let glows = try XCTUnwrap(glowValue as? [String])
        let textures = try XCTUnwrap(textureValue as? [String])
        XCTAssertEqual(glows.first, "none")
        XCTAssertEqual(textures.first, "none")
        let frames = Int(2.4 * Self.fps)
        for glow in glows where glow != "none" {
            try await Self.renderLoop(selector: "glowID:'\(glow)', textureID:'none'", prefix: "look-glow-\(glow)", frames: frames, into: out, webView: webView)
        }
        for texture in textures where texture != "none" {
            try await Self.renderLoop(selector: "glowID:'none', textureID:'\(texture)'", prefix: "look-texture-\(texture)", frames: frames, into: out, webView: webView)
        }
        print("look element frames: \(out.path) glows=\(glows.count - 1) textures=\(textures.count - 1) frames=\(frames)")
    }
}

private var delegateKey = 0

private final class LookNavigationDelegate: NSObject, WKNavigationDelegate {
    var didFinish: (() -> Void)?
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { didFinish?() }
}
