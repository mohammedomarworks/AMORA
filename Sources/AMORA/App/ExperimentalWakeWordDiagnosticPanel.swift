#if DEBUG
import SwiftUI

@MainActor
final class ExperimentalWakeWordDiagnosticPanelState: ObservableObject {
    @Published var candidateStatus = "Loading frozen candidate…"
    @Published var modelHash = "not verified"
    @Published var microphoneAuthorization = "checking"
    @Published var inputDevice = "unavailable"
    @Published var inputRate = "unknown"
    @Published var captureStatus = "Waiting"
    @Published var captureActive = false
    @Published var framesReceived: Int64 = 0
    @Published var resampledSamples: Int64 = 0
    @Published var inferenceWindows = 0
    @Published var finiteScores = 0
    @Published var nonfiniteScores = 0
    @Published var latestScore = "—"
    @Published var maximumScore = "—"
    @Published var latestScoreTime = "—"
    @Published var detectionState = "No threshold crossing"
    @Published var sessionID = "not started"
    @Published var activeMarker = "None"
    @Published var lastAction = "No marker action yet"
    @Published var exportStatus = "Trace export ready"
    @Published var canExport = true
}

@MainActor
struct ExperimentalWakeWordDiagnosticPanel: View {
    @ObservedObject var state: ExperimentalWakeWordDiagnosticPanelState
    let onMarker: (String, String) -> String
    let onStop: () -> Void
    let onExportTrace: () -> String
    let onCopyTrace: () -> String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("AMORA Candidate-05 Marked Speech Diagnostic")
                .font(.largeTitle.bold())
            GroupBox("Frozen model") {
                VStack(alignment: .leading, spacing: 6) {
                    Text(state.candidateStatus).font(.headline)
                    Text("SHA-256: \(state.modelHash)").font(.caption.monospaced()).textSelection(.enabled)
                    Text("Threshold \(String(format: "%.2f", ExperimentalCoreMLModel.threshold)) · 16 kHz mono · 1.28 s window · 80 ms stride · two consecutive hits")
                        .font(.callout)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            GroupBox("Live diagnostic status · session \(state.sessionID)") {
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 5) {
                    GridRow { Text("Microphone"); Text(state.microphoneAuthorization); Text("Capture"); Text(state.captureActive ? "ACTIVE" : "STOPPED") }
                    GridRow { Text("Input"); Text(state.inputDevice); Text("Format"); Text(state.inputRate) }
                    GridRow { Text("Frames"); Text("\(state.framesReceived)"); Text("Resampled 16 kHz"); Text("\(state.resampledSamples)") }
                    GridRow { Text("Windows"); Text("\(state.inferenceWindows)"); Text("Finite / invalid scores"); Text("\(state.finiteScores) / \(state.nonfiniteScores)") }
                    GridRow { Text("Latest score"); Text(state.latestScore); Text("Max score"); Text(state.maximumScore) }
                    GridRow { Text("Latest score time"); Text(state.latestScoreTime); Text("Threshold/detections"); Text(state.detectionState) }
                    GridRow { Text("Marker"); Text(state.activeMarker); Text("Session"); Text(String(state.sessionID.prefix(12))) }
                }.font(.callout.monospaced()).frame(maxWidth: .infinity, alignment: .leading)
                Text(state.captureStatus).font(.caption).padding(.top, 4)
            }
            HStack(spacing: 12) {
                Button("Start AMORA") { record("utterance", "start") }
                    .keyboardShortcut("s", modifiers: [.command])
                    .disabled(!state.captureActive)
                Button("End AMORA") { record("utterance", "end") }
                    .keyboardShortcut("e", modifiers: [.command])
                    .disabled(!state.captureActive)
            }
            HStack(spacing: 12) {
                Button("Start Background-Only Marker") { record("background", "start") }
                    .disabled(!state.captureActive)
                Button("End Background-Only Marker") { record("background", "end") }
                    .disabled(!state.captureActive)
            }
            GroupBox("Live marker state") {
                VStack(alignment: .leading, spacing: 7) {
                    Text("Active: \(state.activeMarker)").font(.headline)
                    Text(state.lastAction).font(.callout.monospaced()).textSelection(.enabled)
                    Text("Each accepted click produces a sample/time receipt in the final text trace.")
                        .font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            GroupBox("Session trace & export") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Button("Export Session Trace") {
                            let path = onExportTrace()
                            state.exportStatus = "Exported trace to: \(path)"
                            state.lastAction = "Exported trace to \(path)"
                        }
                        Button("Copy Trace to Clipboard") {
                            let result = onCopyTrace()
                            state.exportStatus = result
                            state.lastAction = result
                        }
                    }
                    Text(state.exportStatus)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Text("Audio remains in memory only. Manual diagnostic mode cannot trigger AMORA actions or persist microphone audio.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Stop Diagnostic", role: .destructive, action: onStop)
                .keyboardShortcut(.cancelAction)
        }
        .padding(24)
        .frame(minWidth: 800, minHeight: 620)
    }

    private func record(_ kind: String, _ phase: String) {
        let result = onMarker(kind, phase)
        state.lastAction = result
        if result.contains(" start at ") { state.activeMarker = kind == "utterance" ? "AMORA utterance" : "Background-only" }
        if result.contains(" marker closed") { state.activeMarker = "None" }
    }
}
#endif
