import Cocoa
import SwiftUI
import AVFoundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem?
    private var windowManager: WindowManager?
    private var permissionManager: PermissionManager?
    private var wakeObserver: NSObjectProtocol?
    #if DEBUG
    private var experimentalManualTestLaunch = false
    private var experimentalManualTestStopTask: Task<Void, Never>?
    private var experimentalDiagnosticsRefreshTimer: Timer?
    private var experimentalManualTestStartupSummary = "not_started"
    private var experimentalManualTestReportPath: String?
    private var experimentalDiagnosticWindow: NSWindow?
    private var experimentalMarkerAcknowledgements = [String]()
    private var experimentalDiagnosticPanelState = ExperimentalWakeWordDiagnosticPanelState()
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        setlinebuf(stdout)
        setlinebuf(stderr)
        #if DEBUG
        experimentalManualTestLaunch = (Bundle.main.bundleIdentifier?.starts(with: "com.amora.diagnostics.") == true)
            || (CommandLine.arguments.contains("--experimental-wakeword-manual-test")
                && ProcessInfo.processInfo.environment["AMORA_EXPERIMENTAL_WAKEWORD_MODE"] == "manualMicrophone")
        #endif

        NSApp.setActivationPolicy(experimentalManualTestLaunch ? .regular : .accessory)

        if !experimentalManualTestLaunch {
            AppState.shared.handleLaunch()
            windowManager = WindowManager.shared
            permissionManager = PermissionManager.shared
        }

        #if DEBUG
        if experimentalManualTestLaunch {
            experimentalDiagnosticPanelState.captureStatus = "Loading candidate and preparing microphone…"
            showExperimentalDiagnosticWindow()
            WakeWordService.shared.stop()
            Task { @MainActor [weak self] in
                await self?.prepareMarkedDiagnosticLaunch()
            }
            return
        }
        #endif

        setupMenuBar()
        windowManager?.showNotchWindow()

        if NSClassFromString("XCTestCase") == nil {
            let settings = AppState.shared.settings
            let isLocalSelected = settings.aiEnabled && settings.aiProvider == AIProviderKind.local.rawValue
            let isModelReady = AmoraModelManager.shared.checkStatusSync().isReady

            if isLocalSelected && isModelReady {
                Task.detached(priority: .utility) {
                    try? await AmoraLlamaCppRuntime.shared.prewarm()
                }
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                await AmoraAutomationService.shared.recoverAfterRelaunch()
                AMORAContext.shared.refreshFromServices()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        #if DEBUG
        if experimentalManualTestLaunch {
            WakeWordService.shared.stopExperimentalManualMicrophoneTest()
            return
        }
        #endif
        AppState.shared.handleTerminate()
    }

    func applicationWillResignActive(_ notification: Notification) {
        // Keep active or minimize if needed
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        windowManager?.restoreAll()
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "circle.hexagongrid.fill", accessibilityDescription: "AMORA")
            button.toolTip = "AMORA - Your Little Mac Companion"
        }

        let menu = NSMenu()

        #if DEBUG
        if experimentalManualTestLaunch {
            let instructions = NSMenuItem(title: "Marked Speech Test Instructions", action: #selector(showExperimentalMarkerInstructions), keyEquivalent: "")
            instructions.target = self
            menu.addItem(instructions)
            let utteranceStart = NSMenuItem(title: "Mark AMORA Utterance Start", action: #selector(markExperimentalUtteranceStart), keyEquivalent: "")
            utteranceStart.target = self
            menu.addItem(utteranceStart)
            let utteranceEnd = NSMenuItem(title: "Mark AMORA Utterance End", action: #selector(markExperimentalUtteranceEnd), keyEquivalent: "")
            utteranceEnd.target = self
            menu.addItem(utteranceEnd)
            let backgroundStart = NSMenuItem(title: "Mark Background Start", action: #selector(markExperimentalBackgroundStart), keyEquivalent: "")
            backgroundStart.target = self
            menu.addItem(backgroundStart)
            let backgroundEnd = NSMenuItem(title: "Mark Background End", action: #selector(markExperimentalBackgroundEnd), keyEquivalent: "")
            backgroundEnd.target = self
            menu.addItem(backgroundEnd)
            menu.addItem(NSMenuItem.separator())
            let stopExperimentalItem = NSMenuItem(title: "Stop Experimental Wake-Word Test", action: #selector(stopExperimentalWakeWordTest), keyEquivalent: "")
            stopExperimentalItem.target = self
            menu.addItem(stopExperimentalItem)
            menu.addItem(NSMenuItem.separator())
        }
        #endif

        let openItem = NSMenuItem(title: "Show AMORA", action: #selector(openAMORA), keyEquivalent: "o")
        menu.addItem(openItem)

        let quickPanelItem = NSMenuItem(title: "Quick Controls", action: #selector(toggleQuickPanel), keyEquivalent: "p")
        menu.addItem(quickPanelItem)

        let dashboardItem = NSMenuItem(title: "Open Dashboard", action: #selector(openDashboard), keyEquivalent: "d")
        menu.addItem(dashboardItem)

        menu.addItem(NSMenuItem.separator())

        let pauseItem = NSMenuItem(title: "Pause AMORA", action: #selector(pauseAMORA), keyEquivalent: "")
        menu.addItem(pauseItem)

        menu.addItem(NSMenuItem.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        menu.addItem(settingsItem)

        let aboutItem = NSMenuItem(title: "About AMORA", action: #selector(openAbout), keyEquivalent: "")
        menu.addItem(aboutItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit AMORA", action: #selector(quitAMORA), keyEquivalent: "q")
        menu.addItem(quitItem)

        statusItem?.menu = menu
    }

    @objc private func openAMORA() {
        windowManager?.showNotchWindow()
    }

    @objc private func toggleQuickPanel() {
        windowManager?.toggleQuickPanel()
    }

    @objc private func openDashboard() {
        windowManager?.showDashboard()
    }

    @objc private func pauseAMORA() {
        AppState.shared.isPaused.toggle()
        if AppState.shared.isPaused {
            windowManager?.minimizeAll()
        } else {
            windowManager?.restoreAll()
        }
    }

    @objc private func openSettings() {
        windowManager?.showSettings()
    }

    @objc private func openAbout() {
        let alert = NSAlert()
        alert.messageText = "AMORA"
        alert.informativeText = "Your little Mac companion.\nLiving right around your MacBook notch.\n\(AppVersion.shortDisplay)"
        alert.alertStyle = .informational
        alert.runModal()
    }

    @objc private func quitAMORA() {
        NSApp.terminate(nil)
    }

    #if DEBUG
    private func prepareMarkedDiagnosticLaunch() async {
        do {
            _ = try ExperimentalCoreMLModel.load()
            experimentalDiagnosticPanelState.candidateStatus = "Loaded: frozen candidate \(ExperimentalCoreMLModel.candidateID) · threshold \(String(format: "%.2f", ExperimentalCoreMLModel.threshold))"
            experimentalDiagnosticPanelState.modelHash = ExperimentalCoreMLModel.packageTreeSHA256()
        } catch {
            experimentalDiagnosticPanelState.candidateStatus = "Candidate load failed: \(error.localizedDescription)"
            experimentalDiagnosticPanelState.captureStatus = "Microphone capture not started"
            return
        }
        if ProcessInfo.processInfo.environment["AMORA_DIAGNOSTIC_UI_ONLY"] == "1" {
            experimentalDiagnosticPanelState.captureStatus = "UI verification mode — microphone is off; no audio is being captured"
            return
        }
        await startManualWakeWordTestAfterPermissionRequest()
    }

    @objc private func showExperimentalMarkerInstructions() {
        let alert = NSAlert()
        alert.messageText = "Local marked-speech diagnostic"
        alert.informativeText = "Keep AMORA open. For each try, choose Mark AMORA Utterance Start immediately before saying ‘AMORA’ once; choose Mark AMORA Utterance End immediately after. Leave about 2 seconds between tries. Do 5 short tries. Then mark a 10-second quiet/background interval using the two background controls. Wait 2 seconds after each End marker so the overlapping 1.28-second windows can finish. Choose Stop Experimental Wake-Word Test when finished. Only timestamps, signal/feature summaries, and model scores are reported; microphone samples stay in memory and are discarded. Threshold remains \(String(format: "%.2f", ExperimentalCoreMLModel.threshold)) and detections cannot trigger AMORA actions."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    @objc private func markExperimentalUtteranceStart() { _ = recordExperimentalMarker(kind: "utterance", phase: "start") }
    @objc private func markExperimentalUtteranceEnd() { _ = recordExperimentalMarker(kind: "utterance", phase: "end") }
    @objc private func markExperimentalBackgroundStart() { _ = recordExperimentalMarker(kind: "background", phase: "start") }
    @objc private func markExperimentalBackgroundEnd() { _ = recordExperimentalMarker(kind: "background", phase: "end") }

    private func recordExperimentalMarker(kind: String, phase: String) -> String {
        let result = WakeWordService.shared.markExperimentalManualTest(kind: kind, phase: phase)
        let receipt = "\(ISO8601DateFormatter().string(from: Date())) kind=\(kind) phase=\(phase) result=\(result)"
        experimentalMarkerAcknowledgements.append(receipt)
        print("EXPERIMENTAL_MARKER \(receipt)")
        if phase == "end" {
            _ = exportExperimentalSessionTrace()
        }
        return result
    }

    private func exportExperimentalSessionTrace() -> String {
        guard let reportPath = experimentalManualTestReportPath else { return "export unavailable: no report path configured" }
        let report = generateExperimentalSessionReport()
        try? FileManager.default.createDirectory(at: URL(fileURLWithPath: reportPath).deletingLastPathComponent(), withIntermediateDirectories: true)
        try? report.write(toFile: reportPath, atomically: true, encoding: .utf8)
        print("EXPERIMENTAL_WAKEWORD_TRACE_EXPORTED \(reportPath)")
        return reportPath
    }

    private func copyExperimentalSessionTraceToClipboard() -> String {
        let report = generateExperimentalSessionReport()
        NSPasteboard.general.clearContents()
        let success = NSPasteboard.general.setString(report, forType: .string)
        return success ? "Copied full trace (\(report.count) chars) to clipboard" : "Clipboard copy failed"
    }

    private func generateExperimentalSessionReport() -> String {
        let live = WakeWordService.shared.liveExperimentalManualDiagnostics(includeMarkerDetails: true)
        let diagnostics = (live ?? WakeWordService.shared.experimentalManualDiagnostics).map(String.init(describing:)) ?? "unavailable"
        let markerReceipts = experimentalMarkerAcknowledgements.isEmpty ? "none" : experimentalMarkerAcknowledgements.joined(separator: "\n")
        let summary = "diagnostics=\(diagnostics) restored_default_engine=\(WakeWordService.shared.activeEngine.engineName) listening=\(WakeWordService.shared.activeEngine.isListening)"
        return "EXPERIMENTAL_WAKEWORD_MANUAL_TEST\n\(experimentalManualTestStartupSummary)\nexperimental_threshold=\(ExperimentalCoreMLModel.threshold) shadow_only=true audio_persisted=false\nmarker_action_acknowledgements:\n\(markerReceipts)\n\(summary)\n"
    }

    private func startManualWakeWordTestAfterPermissionRequest() async {
        let authorizationBeforeRequest = AVCaptureDevice.authorizationStatus(for: .audio)
        let microphoneAuthorized: Bool
        if authorizationBeforeRequest == .authorized {
            microphoneAuthorized = true
        } else if authorizationBeforeRequest == .notDetermined {
            microphoneAuthorized = await AVCaptureDevice.requestAccess(for: .audio)
        } else {
            microphoneAuthorized = false
        }

        let authorizationAfterRequest = AVCaptureDevice.authorizationStatus(for: .audio)
        experimentalDiagnosticPanelState.microphoneAuthorization = authorizationAfterRequest == .authorized
            ? "Authorized (status 3)"
            : "Denied/unavailable (status \(authorizationAfterRequest.rawValue))"
        experimentalMarkerAcknowledgements.removeAll()
        let started = microphoneAuthorized && WakeWordService.shared.startExperimentalManualMicrophoneTest()
        experimentalDiagnosticPanelState.captureStatus = started
            ? "Microphone capture active · local memory only · AMORA actions disabled"
            : "Capture not active · \(WakeWordService.shared.lastErrorMessage ?? "microphone access unavailable")"
        experimentalDiagnosticPanelState.captureActive = started
        experimentalDiagnosticPanelState.inputDevice = WakeWordService.shared.experimentalManualInputDevice ?? "unavailable"
        experimentalDiagnosticPanelState.inputRate = WakeWordService.shared.experimentalManualInputFormat ?? "unknown"
        if started { refreshExperimentalDiagnostics(); startExperimentalDiagnosticsRefresh() }
        let sessionID = WakeWordService.shared.liveExperimentalManualDiagnostics()?.sessionID ?? UUID().uuidString
        let defaultReport = URL(fileURLWithPath: "/Users/omar/Amora/Tools/WakeWordTraining/artifacts/experiments/\(ExperimentalCoreMLModel.candidateID)/reports/DIAGNOSTIC_PREFLIGHT_\(sessionID).txt")
        experimentalManualTestReportPath = ProcessInfo.processInfo.environment["AMORA_EXPERIMENTAL_WAKEWORD_REPORT_PATH"] ?? defaultReport.path
        let startup = "session_id=\(sessionID) started=\(started) bundle_id=\(Bundle.main.bundleIdentifier ?? "unknown") bundle_path=\(Bundle.main.bundleURL.path) authorization_before=\(authorizationBeforeRequest.rawValue) authorization_after=\(authorizationAfterRequest.rawValue) native_listening=\(WakeWordService.shared.activeEngine.isListening) input_device=\(WakeWordService.shared.experimentalManualInputDevice ?? "unknown") input_format=\(WakeWordService.shared.experimentalManualInputFormat ?? "unknown") model=\(ExperimentalCoreMLModel.modelResourceName).mlpackage model_identity={\(ExperimentalCoreMLModel.bundledPackageIdentity())} threshold=\(ExperimentalCoreMLModel.threshold) consecutive_windows=\(ExperimentalCoreMLModel.minimumConsecutiveWindows) window_seconds=1.28 stride_seconds=0.08 start_error=\(WakeWordService.shared.lastErrorMessage ?? (microphoneAuthorized ? "none" : "microphone access was not granted")) recording_persisted=false action_dispatch=disabled"
        experimentalManualTestStartupSummary = startup
        print("EXPERIMENTAL_WAKEWORD_MANUAL_TEST \(startup)")
        if let reportPath = experimentalManualTestReportPath {
            try? FileManager.default.createDirectory(at: URL(fileURLWithPath: reportPath).deletingLastPathComponent(), withIntermediateDirectories: true)
            try? "startup=\(startup)\n".write(toFile: reportPath, atomically: true, encoding: .utf8)
        }
        if started,
           let rawDuration = ProcessInfo.processInfo.environment["AMORA_EXPERIMENTAL_WAKEWORD_TEST_DURATION_SECONDS"],
           let duration = Double(rawDuration), duration > 0 {
            experimentalManualTestStopTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(duration))
                guard !Task.isCancelled else { return }
                self?.stopExperimentalWakeWordTest()
            }
        }
    }

    private func showExperimentalDiagnosticWindow() {
        let panel = ExperimentalWakeWordDiagnosticPanel(
            state: experimentalDiagnosticPanelState,
            onMarker: { [weak self] kind, phase in self?.recordExperimentalMarker(kind: kind, phase: phase) ?? "marker unavailable: app delegate is gone" },
            onStop: { [weak self] in self?.stopExperimentalWakeWordTest() },
            onExportTrace: { [weak self] in self?.exportExperimentalSessionTrace() ?? "export unavailable: app delegate is gone" },
            onCopyTrace: { [weak self] in self?.copyExperimentalSessionTraceToClipboard() ?? "copy unavailable: app delegate is gone" }
        )
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 850, height: 660),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "AMORA Marked Speech Diagnostic"
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.contentViewController = NSHostingController(rootView: panel)
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        experimentalDiagnosticWindow = window
    }

    func windowWillClose(_ notification: Notification) {
        if experimentalManualTestLaunch && experimentalDiagnosticPanelState.captureActive {
            stopExperimentalWakeWordTest()
        }
    }

    @objc private func stopExperimentalWakeWordTest() {
        experimentalManualTestStopTask?.cancel()
        experimentalManualTestStopTask = nil
        experimentalDiagnosticsRefreshTimer?.invalidate()
        experimentalDiagnosticsRefreshTimer = nil
        refreshExperimentalDiagnostics()
        WakeWordService.shared.stopExperimentalManualMicrophoneTest()
        experimentalDiagnosticPanelState.captureActive = false
        experimentalDiagnosticPanelState.captureStatus = "Microphone capture stopped"
        experimentalDiagnosticWindow?.close()
        experimentalDiagnosticWindow = nil
        let diagnostics = WakeWordService.shared.experimentalManualDiagnostics.map(String.init(describing:)) ?? "unavailable"
        print("EXPERIMENTAL_WAKEWORD_MANUAL_TEST stopped diagnostics=\(diagnostics)")
        if !experimentalManualTestLaunch { WakeWordService.shared.startIfEnabled() }
        let summary = "diagnostics=\(diagnostics) restored_default_engine=\(WakeWordService.shared.activeEngine.engineName) listening=\(WakeWordService.shared.activeEngine.isListening)"
        print("EXPERIMENTAL_WAKEWORD_MANUAL_TEST \(summary)")
        _ = exportExperimentalSessionTrace()
    }

    private func startExperimentalDiagnosticsRefresh() {
        experimentalDiagnosticsRefreshTimer?.invalidate()
        experimentalDiagnosticsRefreshTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshExperimentalDiagnostics() }
        }
    }

    private func refreshExperimentalDiagnostics() {
        guard let diagnostics = WakeWordService.shared.liveExperimentalManualDiagnostics() else { return }
        let state = experimentalDiagnosticPanelState
        state.sessionID = diagnostics.sessionID
        state.framesReceived = diagnostics.inputFrames
        state.resampledSamples = diagnostics.resampledSamples
        state.inferenceWindows = diagnostics.streamingWindows
        state.finiteScores = diagnostics.finiteScoreCount
        state.nonfiniteScores = diagnostics.nonfiniteScoreCount
        state.inputRate = "\(diagnostics.inputSampleRateHz) Hz · \(WakeWordService.shared.experimentalManualInputFormat ?? "format unavailable")"
        state.latestScore = diagnostics.lastScore.map { String(format: "%.6f", $0) } ?? "—"
        state.maximumScore = diagnostics.maximumScore.map { String(format: "%.6f", $0) } ?? "—"
        state.latestScoreTime = diagnostics.latestScoreAudioSeconds.map { String(format: "%.3f s", $0) } ?? "—"
        state.activeMarker = diagnostics.activeMarker.map { $0 == "utterance" ? "AMORA utterance" : "Background-only" } ?? "None"
        state.detectionState = "≥0.93 windows: \(diagnostics.windowsAtOrAboveThreshold) · detections: \(diagnostics.detections)"
        state.captureStatus = "Session \(diagnostics.sessionID) · \(diagnostics.inputBuffers) input buffers · \(diagnostics.streamingWindows) windows scored · latest values are from Core ML"
    }
    #endif
}
