import Foundation
import SwiftUI
import Observation

@Observable @MainActor
final class AppState {
    static let shared = AppState()

    let stateManager = AMORAStateManager.shared
    let settings = SettingsStore()
    let storage = StorageManager.shared

    var isQuickPanelOpen: Bool = false
    var isDashboardOpen: Bool = false
    var isPaused: Bool = false

    private init() {
        initialize()
    }

    private func initialize() {
        storage.load()
        settings.load()
    }

    func handleLaunch() {
        stateManager.transition(to: .idle)
        AMORAContext.shared.refreshFromServices()
        AMORAEventCenter.shared.emit(.launched)
        #if DEBUG
        let manualWakeWordTestRequested = CommandLine.arguments.contains("--experimental-wakeword-manual-test")
            && ProcessInfo.processInfo.environment["AMORA_EXPERIMENTAL_WAKEWORD_MODE"] == "manualMicrophone"
        #else
        let manualWakeWordTestRequested = false
        #endif
        if NSClassFromString("XCTestCase") == nil && settings.wakeWordEnabled && !manualWakeWordTestRequested {
            WakeWordService.shared.startIfEnabled()
        }
    }

    func handleTerminate() {
        WakeWordService.shared.stop()
        AmoraLlamaCppRuntime.shared.unloadSync()
        ClipboardService.shared.stopPolling()
        SystemMonitorService.shared.stopMonitoring()
        MusicService.shared.stopPolling()
        TimerService.shared.stopTimer()
        AMORARobot.shared.stopAnimations()
        storage.save()
        settings.save()
    }
}
