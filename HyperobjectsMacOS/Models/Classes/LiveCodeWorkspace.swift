//
//  LiveCodeWorkspace.swift
//  HyperobjectsMacOS
//
//  The two live-code buffers: the JS script and the post-process shader. The code overlay
//  shows one of them (RenderConfigurations.activeCodeTarget). Both share the overlay style
//  and each window's burned-in overlay, so switching does not move the layout.
//

import SwiftUI
import Combine

enum LiveCodeTarget: String, CaseIterable, Identifiable {
    case javascript = "JavaScript"
    case shader = "Shader"
    var id: String { rawValue }

    var toggled: LiveCodeTarget { self == .javascript ? .shader : .javascript }
}

final class LiveCodeWorkspace: ObservableObject {
    /// Burned-in code per render window. Each window lays the code out at its own size, so
    /// resizing one never rescales the other.
    let mainWindowOverlay = LiveCodeWindowOverlay()
    let secondaryWindowOverlay = LiveCodeWindowOverlay()
    let javascript: LiveCodeSession
    let shader: LiveCodeSession
    /// The active editor across both buffers and both windows.
    let editorFocus = LiveCodeEditorFocus()
    /// Watches the attached shader file (the JS file has the App's FileMonitor).
    let shaderFileMonitor = FileMonitor()

    private var cancellables: Set<AnyCancellable> = []

    init() {
        javascript = LiveCodeSession(language: .javascript, editorFocus: editorFocus)
        shader = LiveCodeSession(language: .metal, editorFocus: editorFocus)
        shader.evaluationMode = .onSave
        // Default shader: passes the input through. Compiled the first time the shader
        // editor is shown (PostProcessAppBindings) or when evaluated.
        shader.startScratch(PostProcessShaderSource.passthroughSource)

        shaderFileMonitor.setCallback { [weak shader] content in
            shader?.fileDidChangeOnDisk(content)
        }

        // One overlay style for both editors.
        javascript.$style.dropFirst()
            .sink { [weak self] style in self?.syncStyle(style, to: self?.shader) }
            .store(in: &cancellables)
        shader.$style.dropFirst()
            .sink { [weak self] style in self?.syncStyle(style, to: self?.javascript) }
            .store(in: &cancellables)
    }

    /// @Published emits in willSet, before the source has the new value, so without the
    /// guard the copy back would recurse.
    private var isSyncingStyle = false

    private func syncStyle(_ style: LiveCodeOverlayStyle, to target: LiveCodeSession?) {
        guard !isSyncingStyle, let target, target.style != style else { return }
        isSyncingStyle = true
        target.style = style
        isSyncingStyle = false
    }

    func session(for target: LiveCodeTarget) -> LiveCodeSession {
        target == .shader ? shader : javascript
    }

    /// The burned-in overlay of the render window with this role (nil: no code overlay).
    func windowOverlay(for role: CodeOverlayRole) -> LiveCodeWindowOverlay? {
        switch role {
        case .main: return mainWindowOverlay
        case .secondary: return secondaryWindowOverlay
        case .none: return nil
        }
    }

    /// Drops the burned-in snapshots of both windows (burned-in mode or the overlay turned off).
    func clearBurnedInOverlays() {
        mainWindowOverlay.state.clear()
        secondaryWindowOverlay.state.clear()
    }

    /// Replaces the shader buffer with an example (as an unsaved scratch buffer, so an attached
    /// file is never overwritten) and applies it.
    func loadShaderExample(_ example: PostProcessShaderSource.Example) {
        startShaderScratch(example.source)
        shader.evaluateBuffer()
    }

    /// Detaches the shader file (if any) and starts a scratch buffer with `source`.
    func startShaderScratch(_ source: String) {
        if shaderFileMonitor.isMonitoring {
            shaderFileMonitor.stopMonitoring()
        }
        shader.startScratch(source)
    }

    /// Starts watching `url`; its contents replace the buffer and are applied.
    func attachShaderFile(_ url: URL) {
        shader.attach(url: url)
        shaderFileMonitor.startMonitoring(url: url)
    }
}

/// Non-observing environment entry for views that only pass the workspace along (RenderView).
private struct LiveCodeWorkspaceKey: EnvironmentKey {
    static let defaultValue: LiveCodeWorkspace? = nil
}

extension EnvironmentValues {
    var liveCodeWorkspace: LiveCodeWorkspace? {
        get { self[LiveCodeWorkspaceKey.self] }
        set { self[LiveCodeWorkspaceKey.self] = newValue }
    }
}
