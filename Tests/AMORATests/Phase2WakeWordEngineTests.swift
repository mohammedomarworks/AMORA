import XCTest
import AVFoundation
import CoreML
import Speech
@testable import AMORA

@MainActor
final class Phase2WakeWordEngineTests: XCTestCase {

    override func setUp() async throws {
        try await super.setUp()
        AppState.shared.settings.wakeWordEnabled = false
    }

    override func tearDown() async throws {
        AppState.shared.settings.wakeWordEnabled = false
        try await super.tearDown()
    }

    func testWakeWordEngineModeCasesAndDisplayNames() {
        let modes = WakeWordEngineMode.allCases
        XCTAssertEqual(modes.count, 4)
        XCTAssertTrue(modes.contains(.productionHeuristic))
        XCTAssertTrue(modes.contains(.coreML))
        XCTAssertTrue(modes.contains(.appleSpeechFallback))
        XCTAssertTrue(modes.contains(.hybrid))

        XCTAssertEqual(WakeWordEngineMode.productionHeuristic.displayName, "Legacy Acoustic Heuristic (Experimental)")
        XCTAssertEqual(WakeWordEngineMode.coreML.displayName, "On-Device Core ML (Acoustic)")
        XCTAssertEqual(WakeWordEngineMode.appleSpeechFallback.displayName, "Apple Speech Recognizer (On-Device Speech)")
        XCTAssertEqual(WakeWordEngineMode.hybrid.displayName, "Hybrid (Core ML + Apple Speech)")
    }

    func testResolveDefaultEngine() {
        let engine = WakeWordService.resolveDefaultEngine()
        XCTAssertNotNil(engine)
        XCTAssertFalse(engine.engineName.isEmpty)
    }

    func testAppleSpeechWakeWordEngineBasics() throws {
        let engine = AppleSpeechWakeWordEngine()
        XCTAssertEqual(engine.wakePhrase, "AMORA")
        XCTAssertTrue(engine.engineName.contains("Apple Speech"))
        XCTAssertFalse(engine.isListening)

        // Starting in test environment (XCTestCase active) safely activates stub mode without audio hardware failure
        var detectedResult: WakeWordDetectionResult?
        try engine.start(
            onWakeWordDetected: { res in detectedResult = res },
            onError: { _ in }
        )
        XCTAssertTrue(engine.isListening)
        XCTAssertFalse(engine.isPaused)

        engine.pause()
        XCTAssertTrue(engine.isPaused)

        engine.resume()
        XCTAssertFalse(engine.isPaused)

        engine.stop()
        XCTAssertFalse(engine.isListening)
        _ = detectedResult
    }

    func testCoreMLAcousticWakeWordEngineBasics() throws {
        let engine07 = CoreMLAcousticWakeWordEngine(useCandidate08: false)
        XCTAssertTrue(engine07.engineName.contains("Candidate-07"))
        XCTAssertEqual(engine07.wakePhrase, "AMORA")

        let engine08 = CoreMLAcousticWakeWordEngine(useCandidate08: true)
        XCTAssertTrue(engine08.engineName.contains("Candidate-08"))

        try engine07.start(
            onWakeWordDetected: { _ in },
            onError: { _ in }
        )
        XCTAssertTrue(engine07.isListening)
        engine07.stop()
        XCTAssertFalse(engine07.isListening)
    }

    func testHybridWakeWordEngineBasics() throws {
        let engine = HybridWakeWordEngine()
        XCTAssertTrue(engine.engineName.contains("Hybrid"))
        XCTAssertTrue(engine.wakePhrase.contains("AMORA"))

        try engine.start(
            onWakeWordDetected: { _ in },
            onError: { _ in }
        )
        XCTAssertTrue(engine.isListening)
        engine.pause()
        XCTAssertTrue(engine.isPaused)
        engine.resume()
        XCTAssertFalse(engine.isPaused)
        engine.stop()
        XCTAssertFalse(engine.isListening)
    }

    func testNotchHandoffWithHybridEngine() async {
        let mock = MockWakeWordEngine(isAvailable: true)
        var presentationCount = 0
        let service = WakeWordService(
            engine: mock,
            presentAssistant: {
                presentationCount += 1
            }
        )

        AppState.shared.settings.wakeWordEnabled = true
        service.startIfEnabled()
        XCTAssertTrue(service.isStandby)

        mock.simulateWakeWordDetected(wakePhrase: "Hey Amora", confidence: 0.99)
        XCTAssertEqual(presentationCount, 1, "Assistant/Notch UI must expand immediately upon wake trigger")
        XCTAssertTrue(mock.wasPauseCalled, "Wake engine must pause during active voice session")
        XCTAssertEqual(service.state, .activeVoiceSession)
        XCTAssertEqual(AppState.shared.stateManager.currentState, .listening)

        // Simulate voice session completion
        service.notifyVoiceSessionEnded()
        XCTAssertTrue(mock.wasResumeCalled, "Wake engine must resume listening when voice session finishes")
        XCTAssertTrue(service.isStandby)

        service.stop()
    }
}
