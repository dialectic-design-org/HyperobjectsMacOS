//
//  RecordingControlsView.swift
//  HyperobjectsMacOS
//
//  "Recording" section of Render Configurations, the red recording badge on the main render
//  view, and the Recording menu (Cmd+Shift+R).
//

import SwiftUI

struct RecordingControlsView: View {
    @EnvironmentObject var sceneManager: SceneManager
    @EnvironmentObject var renderConfigurations: RenderConfigurations
    @EnvironmentObject var recorder: RenderRecorder

    private var isIdle: Bool { recorder.state == .idle }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Recording").font(.headline)

            HStack {
                Button {
                    recorder.toggle(sceneName: sceneManager.currentScene.name)
                } label: {
                    switch recorder.state {
                    case .idle: Label("Record", systemImage: "record.circle")
                    case .recording: Label("Stop", systemImage: "stop.circle.fill")
                    case .finishing: Label("Finishing…", systemImage: "hourglass")
                    }
                }
                .tint(recorder.state == .recording ? .red : nil)
                .disabled(recorder.state == .finishing)

                Text(progressText)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(recorder.state == .recording ? .red : .secondary)
            }

            Group {
                Picker("Source", selection: $recorder.settings.source) {
                    ForEach(RecordingSource.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Format", selection: $recorder.settings.format) {
                    ForEach(RecordingFormat.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Frame rate", selection: $recorder.settings.fps) {
                    ForEach(RecordingHelpers.frameRates, id: \.self) { Text("\($0) fps").tag($0) }
                }
                .pickerStyle(.segmented)
                HStack {
                    Text("Length")
                    TextField("until stopped", text: $recorder.durationText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)
                    Text("seconds or m:ss").font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Include audio input", isOn: $recorder.settings.includeAudio)
            }
            .disabled(!isIdle)

            if renderConfigurations.resolutionMode == .dynamic {
                Text("Tip: set Resolution to Fixed pixels for an exact video size; the video keeps the size the window had when recording started.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Text("Save to:")
                Text(recorder.outputFolder.path)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(recorder.outputFolder.path)
                    .textSelection(.enabled)
            }
            .font(.caption)
            HStack {
                Button("Choose Folder…") { recorder.chooseFolder() }
                if recorder.usesCustomFolder {
                    Button("Use ~/Movies/Hyperobjects") { recorder.useDefaultFolder() }
                }
            }
            .disabled(!isIdle)

            if let last = recorder.lastRecordingURL {
                HStack {
                    Text("Last: \(last.lastPathComponent)")
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("Reveal in Finder") { recorder.revealLastRecording() }
                }
            }

            if let error = recorder.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var progressText: String {
        guard recorder.state != .idle else { return "" }
        var text = RecordingHelpers.formatDuration(recorder.elapsed)
        if case .success(let limit?) = RecordingHelpers.parseDuration(recorder.durationText) {
            text += " / " + RecordingHelpers.formatDuration(limit)
        }
        if recorder.droppedFrames > 0 {
            text += " · \(recorder.droppedFrames) dropped"
        }
        return text
    }
}

/// Small "● REC 0:12" badge. Drawn by SwiftUI on top of the view, so it is not in the recording.
struct RecordingIndicator: View {
    @ObservedObject var recorder: RenderRecorder

    var body: some View {
        if recorder.state != .idle {
            HStack(spacing: 6) {
                Circle().fill(Color.red).frame(width: 10, height: 10)
                Text(recorder.state == .finishing ? "SAVING" : "REC \(RecordingHelpers.formatDuration(recorder.elapsed))")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.6), in: Capsule())
        }
    }
}

struct RecordingCommands: Commands {
    @ObservedObject var recorder: RenderRecorder
    @ObservedObject var sceneManager: SceneManager

    var body: some Commands {
        CommandMenu("Recording") {
            Button(recorder.state == .recording ? "Stop Recording" : "Start Recording") {
                recorder.toggle(sceneName: sceneManager.currentScene.name)
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(recorder.state == .finishing)

            Button("Reveal Last Recording in Finder") { recorder.revealLastRecording() }
                .disabled(recorder.lastRecordingURL == nil)
        }
    }
}
