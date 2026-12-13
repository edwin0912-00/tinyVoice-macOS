import XCTest
@testable import AEDWhisper

/// 2 November, the owner: "завис ... секунд на десять і потім повернув
/// попередній текст". Measured: Parakeet said "no speech" on a 6.4 s take
/// and the cold Whisper Medium fallback cost 25.1 s. The fallback model
/// now loads once in the background after launch.
final class WhisperEngineFallbackTests: XCTestCase {
    private actor Loads {
        var models: [TranscriptionModel] = []
        func record(_ model: TranscriptionModel) { models.append(model) }
    }

    func testTheFallbackLoadsOnceInTheBackgroundWhileParakeetIsSelected() async {
        let loads = Loads()
        let engine = WhisperEngine()
        engine.selectedModelOverrideForTesting = .parakeetTDTv3
        engine.whisperLoaderForTesting = { model in
            await loads.record(model)
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        async let first: Void = engine.warmUpFallback()
        async let second: Void = engine.warmUpFallback()
        _ = await (first, second)
        await engine.warmUpFallback()
        let models = await loads.models
        XCTAssertEqual(models, [.whisperMedium], "one load, however many callers")
        XCTAssertTrue(engine.isFallbackWarmForTesting)
    }

    func testNothingWarmsWhenWhisperItselfIsSelected() async {
        let loads = Loads()
        let engine = WhisperEngine()
        engine.selectedModelOverrideForTesting = .whisperMedium
        engine.whisperLoaderForTesting = { model in await loads.record(model) }
        await engine.warmUpFallback()
        let models = await loads.models
        XCTAssertEqual(models, [])
        XCTAssertFalse(engine.isFallbackWarmForTesting)
    }

    func testAFailedWarmUpIsNotWarmAndCanBeRetried() async {
        let loads = Loads()
        let engine = WhisperEngine()
        engine.selectedModelOverrideForTesting = .parakeetTDTv3
        struct Refused: Error {}
        engine.whisperLoaderForTesting = { model in
            await loads.record(model)
            if await loads.models.count == 1 { throw Refused() }
        }
        await engine.warmUpFallback()
        XCTAssertFalse(engine.isFallbackWarmForTesting)
        await engine.warmUpFallback()
        XCTAssertTrue(engine.isFallbackWarmForTesting)
        let models = await loads.models
        XCTAssertEqual(models, [.whisperMedium, .whisperMedium])
    }
}
