//
//  LiveCodeEditorFocus.swift
//  HyperobjectsMacOS
//
//  Both render windows can show an editor for the same buffer. One of them is active: the
//  editable editor that last took the keyboard focus. Its selection is the shared caret, and
//  commands that act on "the editor" (Focus Editor, parameter insertion, the search panel) go
//  to exactly one window: the active one, or else the window the performer used last.
//

import AppKit
import Combine

/// Shared by the sessions of a workspace. Main thread only.
final class LiveCodeEditorFocus: ObservableObject {
    private struct Entry {
        weak var textView: LiveCodeTextView?
        let window: CodeOverlayRole
        weak var session: LiveCodeSession?
    }

    private var entries: [Entry] = []

    /// The editor whose selection is the shared caret. Not @Published: editors read it while
    /// handling events; observers are told on the next turn (see `activeEditorDidChange`).
    private(set) weak var activeTextView: LiveCodeTextView?

    /// Window of the last active editor. Kept when that editor goes away, so e.g. switching
    /// between the JS and shader editor keeps working in the same window.
    private(set) var lastActiveWindow: CodeOverlayRole = .main

    func register(_ textView: LiveCodeTextView, window: CodeOverlayRole, session: LiveCodeSession) {
        entries.removeAll { $0.textView == nil || $0.textView === textView }
        entries.append(Entry(textView: textView, window: window, session: session))
    }

    func unregister(_ textView: LiveCodeTextView) {
        entries.removeAll { $0.textView == nil || $0.textView === textView }
        if activeTextView === textView { setActive(nil) }
    }

    /// The editor took the keyboard focus (or its window became key with it focused).
    func activate(_ textView: LiveCodeTextView) {
        guard textView.isEditable, let entry = entries.first(where: { $0.textView === textView }) else { return }
        lastActiveWindow = entry.window
        if activeTextView !== textView { setActive(textView) }
    }

    /// The editor became read-only.
    func deactivate(_ textView: LiveCodeTextView) {
        if activeTextView === textView { setActive(nil) }
    }

    func isActive(_ textView: NSTextView) -> Bool { activeTextView === textView }

    /// The editor of `session` that commands act on: the active one, else the editable one in
    /// the window used last, else any editable one. nil when no editable editor is shown.
    func target(for session: LiveCodeSession) -> LiveCodeTextView? {
        let editable = entries.filter { $0.session === session && $0.textView?.isEditable == true }
        if let active = activeTextView, editable.contains(where: { $0.textView === active }) { return active }
        return (editable.first { $0.window == lastActiveWindow } ?? editable.first)?.textView
    }

    /// The window of `target(for:)`, or the window used last when there is no editable editor.
    func targetWindow(for session: LiveCodeSession) -> CodeOverlayRole {
        guard let target = target(for: session) else { return lastActiveWindow }
        return entries.first { $0.textView === target }?.window ?? lastActiveWindow
    }

    private func setActive(_ textView: LiveCodeTextView?) {
        activeTextView = textView
        // Editors switch between their real caret and the shared-caret marker; tell them on
        // the next turn, since this can happen inside a view update.
        DispatchQueue.main.async { [weak self] in self?.objectWillChange.send() }
    }
}
