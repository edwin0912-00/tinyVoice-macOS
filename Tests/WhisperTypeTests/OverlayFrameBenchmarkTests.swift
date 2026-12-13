import WebKit
import XCTest
@testable import AEDWhisper

/// Measures what one frame of the live renderer costs, per style and per
/// element, in a real web view at the overlay's size and pixel density. The
/// runtime's own `renderCurrentFrame` is driven by hand 240 times over a
/// sweep of levels, and its frame profile is read back. Opt-in:
/// `TINYVOICE_BENCH=1`; the JSON lands in `TINYVOICE_BENCH_OUT` when set.
///
/// 20 October, the owner: "відполіруй, щоб все працювало чітко як годинник
/// і не тормозило ніколи". These numbers are the before and after.
final class OverlayFrameBenchmarkTests: XCTestCase {

    @MainActor
    func testMeasureFrameCostPerStyleAndElement() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TINYVOICE_BENCH"] == "1")
        let directory = ProcessInfo.processInfo.environment["TINYVOICE_BENCH_DIR"].map { URL(fileURLWithPath: $0) }
        let webView = try await OverlayLookProbeTests.loadRuntime(directory: directory)
        let script = """
        (() => {
          const r = window.__overlayRuntime;
          if (!r) return JSON.stringify({error: 'no runtime'});
          const now = () => performance.now();
          // An older renderer has no frame profile; the wall clock around each
          // frame works for every version and is what before/after compares.
          const hasProfile = typeof r.frameStats === 'function';
          const hasElements = Array.isArray(window.OverlayCore.glowIDs);
          // Headless, the page may have no layout size yet: give the canvas the
          // overlay's CSS size outright, then size the backing store like the
          // owner's Mac does, 859x224 CSS at a device pixel ratio of 2.
          r.canvas.style.width = '859px';
          r.canvas.style.height = '224px';
          const rect = r.canvas.getBoundingClientRect();
          r.canvas.width = Math.round(rect.width * 2);
          r.canvas.height = Math.round(rect.height * 2);
          r.ctx.setTransform(2, 0, 0, 2, 0, 0);
          const configs = [
            {label: 'hero only', glowID: 'none', textureID: 'none'},
            {label: 'style liquid_shadow', styleID: 'liquid_shadow'},
            {label: 'style tide_mark', styleID: 'tide_mark'},
            {label: 'style ember_line', styleID: 'ember_line'},
            {label: 'style halo_breath', styleID: 'halo_breath'}
          ];
          if (hasElements) {
            for (const id of window.OverlayCore.glowIDs) if (id !== 'none') configs.push({label: 'glow ' + id, glowID: id, textureID: 'none'});
            for (const id of window.OverlayCore.textureIDs) if (id !== 'none') configs.push({label: 'texture ' + id, glowID: 'none', textureID: id});
          } else {
            configs.shift();
          }
          // The same two again at the end: if they come out slower than at
          // the start, the cost is the session's canvas churn, not the style.
          configs.push({label: 'again hero only', glowID: 'none', textureID: 'none'});
          configs.push({label: 'again liquid_shadow', styleID: 'liquid_shadow'});
          const results = {rect: {width: rect.width, height: rect.height}, frames: 240, hasProfile, runs: {}};
          for (const c of configs) {
            r.applyNativeState({styleID: c.styleID || 'liquid_shadow', glowID: c.glowID || null, textureID: c.textureID || null,
              stateID: 'recording', rawLevel: 0.7, quantizedLevel: 11, apertureWidth: 185, apertureHeight: 32,
              visible: true, message: '', reduceMotion: false});
            r.stop();
            r.presence = 1;
            r.transition = null;
            if (Array.isArray(r.historyFrames)) r.historyFrames = []; else r.historyFrames.reset();
            // Warm up once so the first run does not pay for shader and cache setup.
            for (let i = 0; i < 20; i++) { r.smoothLevel = 0.5; r.phaseElapsed += 1 / 60; r.renderCurrentFrame(); }
            if (hasProfile) r.frameStats(true);
            const samples = [];
            for (let i = 0; i < 240; i++) {
              r.smoothLevel = 0.5 + 0.5 * Math.sin(i / 7);
              r.phaseElapsed += 1 / 60;
              const t0 = now();
              r.renderCurrentFrame();
              samples.push(now() - t0);
            }
            samples.sort((a, b) => a - b);
            const run = hasProfile ? r.frameStats(true) : {frames: samples.length};
            const round = (v) => Math.round(v * 100) / 100;
            run.wallMeanMs = round(samples.reduce((a, b) => a + b, 0) / samples.length);
            run.wallP50Ms = round(samples[Math.floor(samples.length * 0.5)]);
            run.wallP95Ms = round(samples[Math.floor(samples.length * 0.95)]);
            run.wallMaxMs = round(samples[samples.length - 1]);
            results.runs[c.label] = run;
          }
          r.applyNativeState({styleID: 'liquid_shadow', glowID: null, textureID: null, visible: false});
          return JSON.stringify(results);
        })();
        """
        let value = try await OverlayLookProbeTests.evaluate(script, in: webView)
        let json = try XCTUnwrap(value as? String)
        let report = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let runs = try XCTUnwrap(report["runs"] as? [String: [String: Any]])
        XCTAssertFalse(runs.isEmpty)
        for (label, run) in runs.sorted(by: { $0.key < $1.key }) {
            let mean = run["meanMs"] as? Double ?? -1
            let max = run["maxMs"] as? Double ?? -1
            let style = run["styleMs"] as? Double ?? -1
            let blit = run["blitMs"] as? Double ?? -1
            let body = run["bodyMs"] as? Double ?? -1
            let copy = run["copyMs"] as? Double ?? -1
            let p50 = run["wallP50Ms"] as? Double ?? -1
            let p95 = run["wallP95Ms"] as? Double ?? -1
            let wallMax = run["wallMaxMs"] as? Double ?? -1
            print(String(format: "bench %-22@ wall p50=%6.2f p95=%6.2f max=%6.2f ms | profile mean=%6.2f max=%6.2f style=%5.2f blit=%5.2f body=%5.2f copy=%5.2f over8=%@ over16=%@",
                         label, p50, p95, wallMax, mean, max, style, blit, body, copy,
                         String(describing: run["over8"] ?? 0), String(describing: run["over16"] ?? 0)))
        }
        if let outPath = ProcessInfo.processInfo.environment["TINYVOICE_BENCH_OUT"] {
            try Data(json.utf8).write(to: URL(fileURLWithPath: outPath))
        }
    }
}
