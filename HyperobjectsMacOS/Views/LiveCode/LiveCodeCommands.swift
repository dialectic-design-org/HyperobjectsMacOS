//
//  LiveCodeCommands.swift
//  HyperobjectsMacOS
//
//  "Live Code" menu. Menu key equivalents are handled before the text view's keyDown, so
//  Cmd+Return evaluates whichever window or view has focus.
//

import SwiftUI
import AppKit

struct LiveCodeCommands: Commands {
    let workspace: LiveCodeWorkspace
    // Observed so the menu items' titles and enabled states follow both editors.
    @ObservedObject var javascript: LiveCodeSession
    @ObservedObject var shader: LiveCodeSession
    @ObservedObject var renderConfigs: RenderConfigurations

    init(workspace: LiveCodeWorkspace, renderConfigs: RenderConfigurations) {
        self.workspace = workspace
        self.javascript = workspace.javascript
        self.shader = workspace.shader
        self.renderConfigs = renderConfigs
    }

    /// The editor the code overlay shows; the commands act on it.
    private var session: LiveCodeSession {
        renderConfigs.activeCodeTarget == .shader ? shader : javascript
    }

    var body: some Commands {
        CommandMenu("Live Code") {
            Button(renderConfigs.codeEvaluateAlsoSaves ? "Evaluate and Save" : "Evaluate") {
                LiveCodeActions.evaluate(session: session, alsoSave: renderConfigs.codeEvaluateAlsoSaves)
            }
            .keyboardShortcut(.return, modifiers: [.command])

            Button("Toggle Comment") {
                // Responder chain: only the focused live-code editor handles this.
                NSApp.sendAction(#selector(LiveCodeTextView.toggleLineComment(_:)), to: nil, from: nil)
            }
            .keyboardShortcut("/", modifiers: [.command])

            Button("Find Parameter…") {
                LiveCodeActions.toggleParameterSearch(session: session, renderConfigs: renderConfigs)
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(session.language != .javascript)

            Button(session.fileURL == nil && session.language == .metal ? "Save (Apply Shader)" : "Save") {
                LiveCodeActions.save(session)
            }
            .keyboardShortcut("s", modifiers: [.command])
            .disabled(session.fileURL == nil && session.language != .metal)

            Divider()

            Toggle("Show Code Overlay", isOn: $renderConfigs.showCodeOverlay)
                .keyboardShortcut("l", modifiers: [.command, .shift])

            Button(renderConfigs.activeCodeTarget == .shader ? "Switch to JavaScript Editor" : "Switch to Shader Editor") {
                LiveCodeActions.switchEditor(workspace: workspace, renderConfigs: renderConfigs)
            }
            .keyboardShortcut("l", modifiers: [.command, .option])

            Button("Focus Editor") {
                renderConfigs.showCodeOverlay = true
                NotificationCenter.default.post(name: .liveCodeFocusEditor, object: nil)
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])

            Button("Increase Font Size") { session.style.fontSize = min(session.style.fontSize + 2, 64) }
                .keyboardShortcut("=", modifiers: [.command])
            Button("Decrease Font Size") { session.style.fontSize = max(session.style.fontSize - 2, 10) }
                .keyboardShortcut("-", modifiers: [.command])
        }
    }
}

enum LiveCodeActions {
    /// Cmd+Return. Evaluates first, so lastEvaluatedText already equals the saved text and the
    /// FileMonitor echo of the save does not evaluate a second time (in any evaluation mode).
    static func evaluate(session: LiveCodeSession, alsoSave: Bool) {
        session.evaluateBuffer()
        if alsoSave, session.fileURL != nil {
            save(session)
        }
    }

    /// Cmd+Shift+P. Opens the parameter search over the active editor (in its window), seeded
    /// with the selected text or with what was typed of a string literal at the caret. Closes
    /// it when it is open.
    static func toggleParameterSearch(session: LiveCodeSession, renderConfigs: RenderConfigurations) {
        let search = session.parameterSearch
        if search.isPresented {
            search.dismiss()
            NotificationCenter.default.post(name: .liveCodeFocusEditor, object: nil)
            return
        }
        renderConfigs.showCodeOverlay = true
        search.present(seed: LiveCodeParameterSnippet.seed(text: session.text, selection: session.selectedRange),
                       in: session.editorFocus.targetWindow(for: session))
    }

    /// ⌥⌘L. Switches the overlay between the JS script and the shader, shows the overlay and
    /// focuses the editor that was switched to.
    static func switchEditor(workspace: LiveCodeWorkspace, renderConfigs: RenderConfigurations) {
        workspace.javascript.parameterSearch.dismiss()
        renderConfigs.activeCodeTarget = renderConfigs.activeCodeTarget.toggled
        renderConfigs.showCodeOverlay = true
        // The new editor is created in the next SwiftUI update.
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .liveCodeFocusEditor, object: nil)
        }
    }

    /// Cmd+S. A shader buffer without a file is applied instead (there is nothing to write).
    static func save(_ session: LiveCodeSession) {
        if session.fileURL == nil && session.language == .metal {
            session.evaluateBuffer()
            return
        }
        do {
            try session.save()
        } catch {
            print("[LiveCode] Save failed: \(error)")
        }
    }
}
