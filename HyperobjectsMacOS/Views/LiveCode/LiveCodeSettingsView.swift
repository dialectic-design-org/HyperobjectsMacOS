//
//  LiveCodeSettingsView.swift
//  HyperobjectsMacOS
//
//  Live code overlay controls, embedded in RenderConfigurationsView.
//

import SwiftUI

struct LiveCodeSettingsView: View {
    @EnvironmentObject var workspace: LiveCodeWorkspace

    var body: some View {
        // The style is shared by both editors; the JS session holds the copy edited here.
        LiveCodeSettingsContent(session: workspace.javascript)
    }
}

private struct LiveCodeSettingsContent: View {
    @EnvironmentObject var renderConfigurations: RenderConfigurations
    @ObservedObject var session: LiveCodeSession

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("LIVE CODE OVERLAY").fontWeight(.bold)

            Toggle("Show code overlay (⇧⌘L)", isOn: $renderConfigurations.showCodeOverlay)

            Picker("Editor (⌥⌘L)", selection: $renderConfigurations.activeCodeTarget) {
                ForEach(LiveCodeTarget.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)

            Picker("Output", selection: $renderConfigurations.codeOverlayOutput) {
                ForEach(CodeOverlayOutput.allCases) { Text($0.rawValue).tag($0) }
            }

            // Both windows show the same code and caret; a read-only window only follows.
            Toggle("Edit in main window", isOn: $renderConfigurations.codeEditableInMainWindow)
            Toggle("Edit in secondary window", isOn: $renderConfigurations.codeEditableInSecondaryWindow)

            Picker("Evaluate (JS)", selection: $session.evaluationMode) {
                ForEach(LiveCodeEvaluationMode.allCases) { Text($0.rawValue).tag($0) }
            }
            if session.evaluationMode == .live {
                HStack {
                    Text("Debounce")
                    Slider(value: $session.liveDebounceSeconds, in: 0.1...2.0)
                    Text(String(format: "%.1fs", session.liveDebounceSeconds))
                }
            }

            Picker("Placement", selection: $session.style.placement) {
                ForEach(LiveCodeOverlayPlacement.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)

            HStack {
                Text("Size")
                Slider(value: $session.style.sizeFraction, in: 0.2...1.0)
            }
            HStack {
                Text("Font")
                Slider(value: $session.style.fontSize, in: 10...64, step: 1)
                Text("\(Int(session.style.fontSize))pt")
            }
            HStack {
                Text("Text opacity")
                Slider(value: $session.style.textOpacity, in: 0.05...1)
                Text("\(Int((session.style.textOpacity * 100).rounded()))%")
            }
            HStack {
                Text("Backdrop")
                Slider(value: $session.style.lineBackdropOpacity, in: 0...1)
            }
            Toggle("Show status bar in read-only windows", isOn: $session.style.showStatusInReadOnlyWindows)

            Divider()
            Text("Optional features").fontWeight(.bold)
            Toggle("⌘↩ also saves the file", isOn: $renderConfigurations.codeEvaluateAlsoSaves)
            Toggle("Show line numbers", isOn: $renderConfigurations.showCodeLineNumbers)
            Toggle("Show console output", isOn: $renderConfigurations.showCodeConsole)
            Toggle("Show input readout", isOn: $renderConfigurations.showCodeInputReadout)
            if renderConfigurations.showCodeInputReadout {
                TextField("inputState keys (comma separated, dotted paths allowed)",
                          text: $renderConfigurations.codeInputReadoutKeys)
                    .textFieldStyle(.roundedBorder)
            }
        }
    }
}
