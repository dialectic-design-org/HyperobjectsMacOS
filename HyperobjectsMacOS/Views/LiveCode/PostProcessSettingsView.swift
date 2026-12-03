//
//  PostProcessSettingsView.swift
//  HyperobjectsMacOS
//
//  Post-process shader controls, embedded in RenderConfigurationsView.
//

import SwiftUI

struct PostProcessSettingsView: View {
    @EnvironmentObject var workspace: LiveCodeWorkspace

    var body: some View {
        PostProcessSettingsContent(workspace: workspace, session: workspace.shader)
    }
}

private struct PostProcessSettingsContent: View {
    @EnvironmentObject var renderConfigurations: RenderConfigurations
    @EnvironmentObject var manager: PostProcessShaderManager
    let workspace: LiveCodeWorkspace
    @ObservedObject var session: LiveCodeSession

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("POST-PROCESS SHADER").fontWeight(.bold)

            Toggle("Post-process enabled", isOn: $renderConfigurations.postProcessEnabled)

            Button("Edit shader in the code overlay") {
                renderConfigurations.activeCodeTarget = .shader
                renderConfigurations.showCodeOverlay = true
            }

            Picker("Evaluate (shader)", selection: $session.evaluationMode) {
                ForEach(LiveCodeEvaluationMode.allCases) { Text($0.rawValue).tag($0) }
            }
            if session.evaluationMode == .live {
                HStack {
                    Text("Debounce")
                    Slider(value: $session.liveDebounceSeconds, in: 0.1...2.0)
                    Text(String(format: "%.1fs", session.liveDebounceSeconds))
                }
            }

            HStack {
                Text("Loop limit")
                TextField("Loop limit", value: $renderConfigurations.postProcessLoopLimit, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
                Stepper("", value: $renderConfigurations.postProcessLoopLimit,
                        in: PostProcessShaderSource.loopLimitRange, step: 1024)
                    .labelsHidden()
                Text("iterations per loop")
                    .foregroundStyle(.secondary)
            }

            Text("Load example")
            WrappingHStack(spacing: 4, lineSpacing: 4) {
                ForEach(PostProcessShaderSource.Example.allCases) { example in
                    Button(example.rawValue) {
                        workspace.loadShaderExample(example)
                        renderConfigurations.activeCodeTarget = .shader
                    }
                }
            }

            HStack(spacing: 6) {
                if manager.isCompiling {
                    ProgressView().controlSize(.small)
                }
                Text("\(session.displayName): \(manager.statusText)")
                    .foregroundStyle(.secondary)
            }
            if let fault = manager.runtimeFault {
                Text(fault)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let error = session.errorMessage {
                Text(session.errorLine.map { "line \($0): \(error)" } ?? error)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
