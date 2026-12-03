//
//  ShaderFileSelector.swift
//  HyperobjectsMacOS
//
//  File controls for the post-process shader, next to the JS CodeFileSelector.
//

import SwiftUI
import UniformTypeIdentifiers

struct ShaderFileSelector: View {
    @EnvironmentObject var workspace: LiveCodeWorkspace

    var body: some View {
        ShaderFileSelectorContent(workspace: workspace,
                                  session: workspace.shader,
                                  fileMonitor: workspace.shaderFileMonitor)
    }
}

private struct ShaderFileSelectorContent: View {
    @EnvironmentObject var manager: PostProcessShaderManager
    let workspace: LiveCodeWorkspace
    @ObservedObject var session: LiveCodeSession
    @ObservedObject var fileMonitor: FileMonitor
    @State private var isFilePickerPresented = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button(action: { isFilePickerPresented = true }) {
                    Label("Select Shader File", systemImage: "doc.text")
                }

                Button(role: .destructive) {
                    // Back to the default passthrough buffer (not applied) and no post-processing.
                    workspace.startShaderScratch(PostProcessShaderSource.passthroughSource)
                    manager.unload()
                } label: {
                    Label("Unload Shader", systemImage: "xmark.circle")
                }
                .disabled(!manager.hasProgram && session.fileURL == nil)

                Button {
                    workspace.loadShaderExample(.passthrough)
                } label: {
                    Label("New Shader Scratch", systemImage: "square.and.pencil")
                }

                Text(session.displayName)
                    .foregroundColor(.secondary)
                if fileMonitor.isMonitoring {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 8, height: 8)
                    Text("Monitoring")
                        .font(.caption)
                        .foregroundColor(.green)
                }

                Spacer()

                if manager.isCompiling {
                    ProgressView().controlSize(.small)
                }
                Text(manager.statusText)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal)

            if let message = manager.runtimeFault ?? session.errorMessage {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                    Text(session.errorLine.map { "line \($0): \(message)" } ?? message)
                        .font(.caption)
                        .foregroundColor(.red)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.vertical, 4)
                .background(Color.red.opacity(0.1))
            }
        }
        .padding(.vertical, 4)
        .background(Color(nsColor: .windowBackgroundColor))
        .fileImporter(
            isPresented: $isFilePickerPresented,
            allowedContentTypes: [UTType(filenameExtension: "metal") ?? .text, .plainText],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    // Attach before monitoring: the monitor's initial load fills the buffer
                    // and applies it.
                    workspace.attachShaderFile(url)
                }
            case .failure(let error):
                print("Shader file selection error: \(error)")
            }
        }
    }
}
