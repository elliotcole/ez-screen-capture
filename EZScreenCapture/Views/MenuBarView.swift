import AppKit
import SwiftUI

struct MenuBarView: View {
    @StateObject  private var state    = RecordingState()
    @State        private var recorder = ScreenRecorder()
    @ObservedObject private var overlay = CaptureOverlayWindow.shared.controller
    @ObservedObject private var appModel = AppModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack {
                Image(systemName: "record.circle.fill").foregroundStyle(.red)
                Text("EZ Screen Capture").font(.headline)
                Spacer()
                Button { NSApplication.shared.terminate(nil) } label: {
                    Image(systemName: "xmark.circle").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.bottom, 8)

            Divider()

            // Preset picker (hidden while recording)
            if !state.isRecording {
                ScrollView {
                    PresetPickerView(selectedPreset: $state.selectedPreset)
                }
                .frame(maxHeight: 260)
                .padding(.top, 4)
                // When preset changes, discard any saved area (wrong aspect ratio)
                .onChange(of: state.selectedPreset) { _ in
                    overlay.rect = .zero
                }
            }

            RecordingControlsView(
                state: state,
                isSelecting: overlay.mode == .selection,
                hasArea: overlay.rect != .zero,
                onChooseArea: chooseArea,
                onRecord: startRecording,
                onStop: stopRecording
            )
        }
        .padding(14)
        .frame(width: 300)
        .onAppear {
            appModel.stopRecording = { stopRecording() }
            recorder.onRuntimeError = { error in
                state.isRecording = false
                appModel.isRecording = false
                state.stopTimer()
                state.errorMessage = error.localizedDescription
                CaptureOverlayWindow.shared.hide()
            }
        }
        .onDisappear {
            appModel.stopRecording = nil
        }
    }

    // MARK: - Actions

    private func chooseArea() {
        CaptureOverlayWindow.shared.showSelection(preset: state.selectedPreset)
    }

    private func startRecording() {
        state.errorMessage = nil

        let panel = NSSavePanel()
        panel.title = "Save Recording As"
        panel.nameFieldStringValue = recordingFilename()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }

        // Use the confirmed capture rect if the user chose one.
        let captureRect: CGRect? = overlay.rect != .zero ? overlay.rect : nil

        Task {
            do {
                try await recorder.start(
                    preset: state.selectedPreset,
                    captureAudio: state.captureSystemAudio,
                    outputURL: url,
                    captureRect: captureRect
                )
                state.isRecording = true
                appModel.isRecording = true
                state.lastSavedURL = url
                state.startTimer()
                // Switch overlay to recording indicator if an area was chosen
                if captureRect != nil {
                    CaptureOverlayWindow.shared.showRecording()
                }
            } catch {
                state.errorMessage = error.localizedDescription
                CaptureOverlayWindow.shared.hide()
            }
        }
    }

    private func stopRecording() {
        CaptureOverlayWindow.shared.hide()
        recorder.stop { error in
            state.isRecording = false
            appModel.isRecording = false
            state.stopTimer()
            if let error { state.errorMessage = error.localizedDescription }
        }
    }

    private func recordingFilename() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let p = state.selectedPreset
        return "\(p.platform.rawValue)_\(p.name)_\(formatter.string(from: Date())).mp4"
            .replacingOccurrences(of: " ", with: "_")
    }
}
