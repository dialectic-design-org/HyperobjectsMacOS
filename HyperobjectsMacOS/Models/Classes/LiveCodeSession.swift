//
//  LiveCodeSession.swift
//  HyperobjectsMacOS
//
//  Owns the live-code editor buffer that is shown on top of the render views: the text both
//  windows edit (one text storage, one undo history, one caret), two-way sync with the
//  script file, evaluation through the regular JSEngineManager path, error state, overlay
//  style and the optional info panels (console / input readout).
//

import SwiftUI
import AppKit
import Combine

enum LiveCodeEvaluationMode: String, CaseIterable, Identifiable {
    /// Only Cmd+Return evaluates.
    case manual = "Manual (⌘↩)"
    /// Cmd+S writes the file; the save also evaluates.
    case onSave = "On save (⌘S)"
    /// Debounced evaluation while typing. The last good script keeps running on errors.
    case live = "Live (debounced)"
    var id: String { rawValue }
}

enum LiveCodeOverlayPlacement: String, CaseIterable, Identifiable {
    case fullscreen = "Fullscreen"
    case left = "Left"
    case right = "Right"
    case bottom = "Bottom"
    var id: String { rawValue }

    /// Rect of the code panel inside a container of `size`, top-left origin (SwiftUI space).
    func rect(in size: CGSize, fraction: CGFloat, margin: CGFloat = 16) -> CGRect {
        let f = min(max(fraction, 0.2), 1.0)
        let inner = CGRect(origin: .zero, size: size).insetBy(dx: margin, dy: margin)
        guard inner.width > 0, inner.height > 0 else { return .zero }
        switch self {
        case .fullscreen:
            return inner
        case .left:
            return CGRect(x: inner.minX, y: inner.minY, width: inner.width * f, height: inner.height)
        case .right:
            let w = inner.width * f
            return CGRect(x: inner.maxX - w, y: inner.minY, width: w, height: inner.height)
        case .bottom:
            let h = inner.height * f
            return CGRect(x: inner.minX, y: inner.maxY - h, width: inner.width, height: h)
        }
    }
}

struct LiveCodeOverlayStyle: Equatable {
    var fontSize: CGFloat = 22
    var lineBackdropOpacity: Double = 0.7
    /// Opacity of the code glyphs (and line numbers); the backdrop has its own slider.
    var textOpacity: Double = 1.0
    var placement: LiveCodeOverlayPlacement = .left
    var sizeFraction: CGFloat = 0.55
    /// Editable windows always show the status strip; read-only windows only with this on.
    var showStatusInReadOnlyWindows: Bool = false

    /// Font for the secondary panels (console, readout, line numbers).
    var infoFontSize: CGFloat { max(9, fontSize * 0.6) }
}

/// Visual feedback after an evaluation (whole-buffer flash).
struct LiveCodeEvalFlash: Equatable {
    let id = UUID()
    let succeeded: Bool
}

/// An error shown in the overlay. `line` is 1-based in the user's script.
struct LiveCodeError: Equatable {
    var message: String
    var line: Int?
}

/// One line of the optional input readout panel.
struct LiveCodeReadoutRow: Equatable, Hashable {
    var key: String
    var value: String
}

enum LiveCodeLanguage {
    case javascript
    /// The post-process shader (Metal Shading Language).
    case metal

    var scratchName: String { self == .metal ? "scratch.metal" : "scratch.js" }
}

final class LiveCodeSession: ObservableObject {
    let language: LiveCodeLanguage

    /// `editorFocus` is shared by the sessions of one workspace, so commands reach the window
    /// the performer used last whichever buffer is shown.
    init(language: LiveCodeLanguage = .javascript, editorFocus: LiveCodeEditorFocus = LiveCodeEditorFocus()) {
        self.language = language
        self.editorFocus = editorFocus
        self.highlighter = LiveCodeSyntaxHighlighter(language: language)
        textStorage.delegate = highlighter
        applyStyleToBuffer()
    }

    // MARK: Buffer
    @Published var text: String = "" {
        didSet {
            guard text != oldValue else { return }
            replaceBufferIfNeeded()
            textDidChange()
        }
    }
    /// The shared caret/selection: set by the active editor, followed by every other editor
    /// of this session (in either window).
    @Published var selectedRange = NSRange(location: 0, length: 0)

    /// The text every editor of this session edits. Each window's NSTextView attaches its own
    /// layout manager to it (TextKit 1), so a keystroke in either window lands in this one
    /// buffer and each window lays it out at its own size. `text` mirrors it as a String.
    let textStorage = NSTextStorage()
    /// One undo history for the buffer, whichever window an edit was made in.
    let undoManager = UndoManager()
    /// Highlights the shared buffer (its delegate), once per edit.
    let highlighter: LiveCodeSyntaxHighlighter
    /// Which editor is active; routes focus and parameter insertion to one window.
    let editorFocus: LiveCodeEditorFocus

    /// Scroll position published by the editor the performer scrolls, applied by the others.
    let scrollAnchors = PassthroughSubject<LiveCodeScrollAnchor, Never>()
    /// The editor whose scrolling the others follow: the active editor, or an editor the
    /// performer scrolled with the trackpad or mouse.
    weak var scrollLeader: AnyObject?

    // MARK: File sync
    @Published private(set) var fileURL: URL?
    @Published private(set) var lastSavedText: String = ""
    @Published private(set) var pendingExternalText: String?

    // MARK: Evaluation
    @Published private(set) var lastEvaluatedText: String = ""
    @Published var evaluationMode: LiveCodeEvaluationMode = .manual
    @Published var liveDebounceSeconds: Double = 0.5
    @Published private(set) var flash: LiveCodeEvalFlash?

    // MARK: Errors
    // Two sources: the result of the last evaluation from the editor (sticky until the next
    // evaluation succeeds) and the engine's current error (e.g. a runtime error thrown by the
    // running script in the 120 Hz loop). The evaluation error wins: with per-frame runs on,
    // the loop keeps running the last good script and would otherwise clear it immediately.
    @Published private(set) var errorMessage: String?
    @Published private(set) var errorLine: Int?
    private var evaluationError: LiveCodeError?
    private var engineError: LiveCodeError?

    // MARK: Style
    @Published var style = LiveCodeOverlayStyle() {
        didSet {
            if style.fontSize != oldValue.fontSize || style.textOpacity != oldValue.textOpacity
                || style.lineBackdropOpacity != oldValue.lineBackdropOpacity {
                applyStyleToBuffer()
            }
        }
    }

    /// Optional info panels (console / input readout). A separate ObservableObject so its
    /// 10 Hz updates never re-render the editor, which observes the session.
    let info = LiveCodeInfoModel()

    /// Parameter search panel (performer only). Also a separate ObservableObject, so typing
    /// in the search field does not re-render the editor.
    let parameterSearch = LiveCodeParameterSearchModel()

    /// Injected by the App. Runs `script` through the regular JSEngineManager path and calls
    /// `done(nil)` on success or `done(error)` on a syntax/runtime error.
    var evaluator: ((_ script: String, _ done: @escaping (LiveCodeError?) -> Void) -> Void)?

    private var liveDebounce: DispatchWorkItem?

    var isDirty: Bool { text != lastSavedText }
    var hasUnevaluatedChanges: Bool { text != lastEvaluatedText }
    var displayName: String { fileURL?.lastPathComponent ?? language.scratchName }

    // MARK: File attachment

    /// Called right before `fileMonitor.startMonitoring(url:)`. The monitor's initial load
    /// arrives through `fileDidChangeOnDisk` and fills the buffer.
    func attach(url: URL) {
        fileURL = url
        lastSavedText = ""
        lastEvaluatedText = ""
        pendingExternalText = nil
        text = ""
    }

    func detach() {
        fileURL = nil
        lastSavedText = text   // buffer stays visible as a scratch buffer, not marked dirty
        pendingExternalText = nil
        lastEvaluatedText = ""
        clearError()
    }

    /// Starts an in-memory buffer that is not backed by a file.
    func startScratch(_ initialText: String) {
        fileURL = nil
        pendingExternalText = nil
        lastEvaluatedText = ""
        text = initialText
        lastSavedText = initialText
        clearError()
    }

    /// Routed from `FileMonitor`'s callback (main thread).
    func fileDidChangeOnDisk(_ content: String) {
        // Echo of our own in-place save.
        if content == lastSavedText {
            if evaluationMode == .onSave, content != lastEvaluatedText {
                evaluate(content)
            }
            return
        }
        let wasDirty = isDirty
        lastSavedText = content
        if wasDirty && !text.isEmpty {
            // The overlay has unsaved edits and the file changed under us: don't clobber either.
            pendingExternalText = content
            return
        }
        pendingExternalText = nil
        text = content
        evaluate(content)   // keeps the original behaviour: saving in an external editor runs the script
    }

    func acceptExternalChange() {
        guard let pending = pendingExternalText else { return }
        pendingExternalText = nil
        text = pending
        lastSavedText = pending
        evaluate(pending)
    }

    func keepLocalChanges() { pendingExternalText = nil }

    // MARK: Evaluation

    func evaluateBuffer() { evaluate(text) }

    func evaluate(_ script: String) {
        liveDebounce?.cancel()
        lastEvaluatedText = script
        guard let evaluator else { return }
        evaluator(script) { [weak self] error in
            guard let self else { return }
            self.flash = LiveCodeEvalFlash(succeeded: error == nil)
            self.evaluationError = error
            self.refreshDisplayedError()
        }
    }

    /// A change that did not come from an editor (file reload, accepted external change,
    /// scratch buffer, shader example) replaces the shared buffer. It is not undoable, so the
    /// undo history is cleared: its entries point at text that is gone. Edits made in an
    /// editor are already in the buffer and pass straight through.
    private func replaceBufferIfNeeded() {
        guard textStorage.string != text else { return }
        let caret = selectedRange.location
        textStorage.replaceCharacters(in: NSRange(location: 0, length: textStorage.length), with: text)
        undoManager.removeAllActions()
        // Keep the caret where it was (clamped), like an editor reloading a file.
        selectedRange = NSRange(location: min(caret, textStorage.length), length: 0)
    }

    private func applyStyleToBuffer() {
        highlighter.font = .monospacedSystemFont(ofSize: style.fontSize, weight: .medium)
        highlighter.backdrop = NSColor.black.withAlphaComponent(style.lineBackdropOpacity)
        highlighter.textOpacity = style.textOpacity
        highlighter.highlight(textStorage)
    }

    /// Called by the scroll leader's editor when it scrolls.
    func publishScrollAnchor(_ anchor: LiveCodeScrollAnchor) {
        scrollAnchors.send(anchor)
    }

    private func textDidChange() {
        guard evaluationMode == .live else { return }
        liveDebounce?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.hasUnevaluatedChanges else { return }
            self.evaluate(self.text)
        }
        liveDebounce = item
        DispatchQueue.main.asyncAfter(deadline: .now() + liveDebounceSeconds, execute: item)
    }

    // MARK: Saving

    enum SaveError: Error { case noFile }

    /// Writes in place (truncate + write) instead of atomically, so FileMonitor's
    /// DispatchSource on the original file descriptor keeps receiving events.
    func save() throws {
        guard let url = fileURL else { throw SaveError.noFile }
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(text.utf8))
        lastSavedText = text
        pendingExternalText = nil
        // FileMonitor fires next; fileDidChangeOnDisk sees the echo and (in .onSave) evaluates.
    }

    #if DEBUG
    func markSavedForTesting() { lastSavedText = text }
    #endif

    // MARK: Errors

    /// Mirrors JSEngineManager's current error (called on change only, never per frame).
    func reportEngineError(_ message: String?, line: Int?) {
        engineError = message.map { LiveCodeError(message: $0, line: line) }
        refreshDisplayedError()
    }

    func clearError() {
        evaluationError = nil
        engineError = nil
        refreshDisplayedError()
    }

    private func refreshDisplayedError() {
        let shown = evaluationError ?? engineError
        if errorMessage != shown?.message { errorMessage = shown?.message }
        if errorLine != shown?.line { errorLine = shown?.line }
    }

    // MARK: Info panels

    func updateConsoleTail(_ tail: [String]) { info.updateConsoleTail(tail) }

    func updateInputReadout(_ rows: [LiveCodeReadoutRow]) { info.updateInputReadout(rows) }
}

final class LiveCodeInfoModel: ObservableObject {
    @Published private(set) var consoleTail: [String] = []
    @Published private(set) var inputReadout: [LiveCodeReadoutRow] = []

    func updateConsoleTail(_ tail: [String]) {
        if consoleTail != tail { consoleTail = tail }
    }

    func updateInputReadout(_ rows: [LiveCodeReadoutRow]) {
        if inputReadout != rows { inputReadout = rows }
    }
}

/// State of the parameter search panel in the code overlay: a query, the matching script
/// parameters and the selected row. Main thread only.
final class LiveCodeParameterSearchModel: ObservableObject {
    /// Number of result rows shown at once; the selection scrolls through the rest.
    static let pageSize = 10

    @Published private(set) var isPresented = false
    /// The window the panel shows in: the one the performer used last. The other window never
    /// shows it (it is often the audience screen).
    @Published private(set) var presentingWindow: CodeOverlayRole = .main
    @Published var query = "" {
        didSet { if query != oldValue { refresh() } }
    }
    @Published private(set) var results: [ScriptParameterMatch] = []
    @Published private(set) var selectedIndex = 0
    /// Index of the first visible result row.
    @Published private(set) var windowStart = 0
    /// Number of parameters that can be searched.
    @Published private(set) var catalogCount = 0

    /// Injected by the App: the parameters a script can set in the current scene.
    var catalogProvider: (() -> [ScriptParameter])?
    private var catalog: [ScriptParameter] = []

    var selected: ScriptParameterMatch? {
        results.indices.contains(selectedIndex) ? results[selectedIndex] : nil
    }

    /// The result rows currently shown, with their index in `results`.
    var visibleResults: [(index: Int, match: ScriptParameterMatch)] {
        let end = min(windowStart + Self.pageSize, results.count)
        guard windowStart < end else { return [] }
        return (windowStart..<end).map { ($0, results[$0]) }
    }

    /// True when the catalog holds parameters of more than one owner (e.g. Cube and the scene).
    var showsOwner: Bool {
        guard let first = catalog.first else { return false }
        return catalog.contains { $0.owner != first.owner }
    }

    func present(seed: String = "", in window: CodeOverlayRole = .main) {
        catalog = catalogProvider?() ?? []
        catalogCount = catalog.count
        if presentingWindow != window { presentingWindow = window }
        isPresented = true
        if query == seed {
            refresh()
        } else {
            query = seed
        }
    }

    func dismiss() {
        if isPresented { isPresented = false }
    }

    func moveSelection(by delta: Int) {
        guard !results.isEmpty else { return }
        select(min(max(selectedIndex + delta, 0), results.count - 1))
    }

    func select(_ index: Int) {
        guard results.indices.contains(index) else { return }
        selectedIndex = index
        if index < windowStart {
            windowStart = index
        } else if index >= windowStart + Self.pageSize {
            windowStart = index - Self.pageSize + 1
        }
    }

    private func refresh() {
        results = ScriptParameterCatalog.search(query, in: catalog)
        selectedIndex = 0
        windowStart = 0
    }
}

/// The top of an editor's visible text: the first character of the line fragment at the top
/// edge, and how far (points) the edge is below that fragment's top (negative inside the top
/// inset). Windows wrap the code at different widths, so the other editors scroll the line
/// fragment holding that character to the same place. Both use the same font, so line
/// fragments have the same height.
struct LiveCodeScrollAnchor: Equatable {
    var characterIndex: Int
    var offset: CGFloat
    /// The editor that scrolled (it ignores its own anchor).
    var source: ObjectIdentifier
}

struct LiveCodeOverlayGeometry: Equatable {
    /// RenderView top-left in window coordinates (top-left origin).
    var origin: CGPoint
    var viewSize: CGSize
}

/// Shared sizing for the info panels so the SwiftUI placeholders (burned-in mode) and the
/// Metal rasterizer reserve exactly the same space.
enum LiveCodePanelMetrics {
    static let padding: CGFloat = 6
    static let spacing: CGFloat = 6

    static func font(size: CGFloat) -> NSFont { .monospacedSystemFont(ofSize: size, weight: .regular) }

    static func lineHeight(fontSize: CGFloat) -> CGFloat {
        ceil(NSLayoutManager().defaultLineHeight(for: font(size: fontSize)))
    }

    static func height(lineCount: Int, fontSize: CGFloat) -> CGFloat {
        lineCount == 0 ? 0 : CGFloat(lineCount) * lineHeight(fontSize: fontSize) + 2 * padding
    }
}

// MARK: - Snapshot for the Metal rasterizer

struct LiveCodeOverlaySnapshot {
    var version: UInt64
    /// Highlighted text (immutable copy of the editor's text storage).
    var attributedText: NSAttributedString
    var caretRange: NSRange?
    var errorLine: Int?
    var errorMessage: String?
    /// Geometry in the editor view's point space (top-left origin).
    var viewSize: CGSize
    /// Frame of the text view's visible area (excluding the line-number gutter).
    var textRect: CGRect
    var textInset: CGSize
    var containerWidth: CGFloat
    var lineFragmentPadding: CGFloat
    var scrollOffsetY: CGFloat
    var fontSize: CGFloat
    var backdropOpacity: Double
    var textOpacity: Double
    /// Evaluation flash, composited over the drawn text while it fades.
    var flashTint: NSColor?
    // Optional features, drawn by the rasterizer in burned-in mode.
    var gutterWidth: CGFloat
    var consoleTail: [String]
    var inputReadout: [LiveCodeReadoutRow]
}

/// Written on main, read from the render thread.
final class LiveCodeOverlayState {
    private let lock = NSLock()
    private var snapshot: LiveCodeOverlaySnapshot?
    private var version: UInt64 = 0

    func publish(_ make: (UInt64) -> LiveCodeOverlaySnapshot) {
        lock.lock(); defer { lock.unlock() }
        version &+= 1
        snapshot = make(version)
    }

    func clear() {
        lock.lock(); snapshot = nil; version &+= 1; lock.unlock()
    }

    func current() -> LiveCodeOverlaySnapshot? {
        lock.lock(); defer { lock.unlock() }
        return snapshot
    }
}

/// The burned-in code of one render window. Each window's editor lays the code out at that
/// window's size and publishes it here; that window's renderer draws only this snapshot. The
/// JS and shader editors of a window share it (only the visible one publishes), so switching
/// between them does not move the layout.
final class LiveCodeWindowOverlay {
    /// Written on main, read from the render thread.
    let state = LiveCodeOverlayState()
    /// Where the window's RenderView sits in its window. Main thread only, and not observed:
    /// the editor reads it when it publishes a snapshot.
    var geometry: LiveCodeOverlayGeometry? {
        didSet { if geometry != oldValue { geometryDidChange?() } }
    }
    /// Set by the window's visible editor, to republish its snapshot when the window is resized
    /// (the editor's own frame notification can arrive before the new geometry does).
    var geometryDidChange: (() -> Void)?
}
