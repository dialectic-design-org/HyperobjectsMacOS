//
//  JSSyntaxHighlighter.swift
//  HyperobjectsMacOS
//

import AppKit

/// The JS highlighter, kept under its original name.
typealias JSSyntaxHighlighter = LiveCodeSyntaxHighlighter

/// Regex-based highlighter (JS or Metal) applied as NSTextStorage attributes.
/// Also applies the per-line backdrop: `.backgroundColor` paints behind glyph runs only,
/// which gives the Hydra-style "highlighted line" look over the visuals.
final class LiveCodeSyntaxHighlighter: NSObject, NSTextStorageDelegate {
    struct Theme {
        var base = NSColor(white: 0.95, alpha: 1)
        var keyword = NSColor(calibratedRed: 1.00, green: 0.47, blue: 0.66, alpha: 1)
        var number = NSColor(calibratedRed: 0.68, green: 0.85, blue: 1.00, alpha: 1)
        var string = NSColor(calibratedRed: 0.65, green: 0.89, blue: 0.53, alpha: 1)
        var comment = NSColor(white: 0.6, alpha: 1)
        var global = NSColor(calibratedRed: 1.00, green: 0.80, blue: 0.40, alpha: 1)
        var type = NSColor(calibratedRed: 0.55, green: 0.90, blue: 0.85, alpha: 1)
    }

    let language: LiveCodeLanguage
    var theme = Theme()
    var font: NSFont = .monospacedSystemFont(ofSize: 22, weight: .medium)
    var backdrop: NSColor = NSColor.black.withAlphaComponent(0.7)
    /// Applied to every foreground colour and to the glyph shadow.
    var textOpacity: CGFloat = 1.0 {
        didSet { glyphShadow = Self.makeShadow(opacity: textOpacity) }
    }

    init(language: LiveCodeLanguage = .javascript) {
        self.language = language
        super.init()
    }

    /// Soft glyph shadow so text stays readable over busy visuals. Fades with the text, so
    /// low text opacity doesn't leave a dark halo behind.
    private var glyphShadow = LiveCodeSyntaxHighlighter.makeShadow(opacity: 1.0)

    private static func makeShadow(opacity: CGFloat) -> NSShadow {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.9 * opacity)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = .zero
        return shadow
    }

    /// A theme colour with the text opacity applied.
    func textColor(_ color: NSColor) -> NSColor {
        color.withAlphaComponent(color.alphaComponent * textOpacity)
    }

    var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: font, .foregroundColor: textColor(theme.base), .backgroundColor: backdrop, .shadow: glyphShadow]
    }

    private static func re(_ pattern: String) -> NSRegularExpression {
        // Patterns are compile-time constants; a failure here is a programming error.
        try! NSRegularExpression(pattern: pattern)
    }

    // MARK: JavaScript
    private static let jsKeyword = re(#"\b(var|let|const|function|return|if|else|for|while|do|break|continue|new|this|typeof|instanceof|in|of|true|false|null|undefined|switch|case|default|try|catch|finally|throw|class|extends)\b"#)
    // Globals provided by JSInternalStateRuntime / JSEngineManager / JSSceneObjects.
    private static let jsGlobal = re(#"\b(inputState|outputState|baseState|internalState|runtime|persist|resetInternalState|internalStateVersion|Weights|Math|console|Cube)\b"#)
    private static let jsNumber = re(#"\b\d+(\.\d+)?([eE][+-]?\d+)?\b"#)
    private static let jsString = re(#""(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'|`(?:[^`\\]|\\.)*`"#)

    // MARK: Metal (post-process shader)
    private static let metalKeyword = re(#"\b(if|else|for|while|do|return|break|continue|switch|case|default|const|constant|constexpr|static|inline|struct|typedef|using|namespace|true|false|thread|device|threadgroup)\b|#\s*\w+"#)
    private static let metalType = re(#"\b(void|bool|char|uchar|short|ushort|int|uint|long|ulong|half|float)([234](x[234])?)?\b|\b(texture2d|sampler|access)\b"#)
    // The post-process API (PostProcessShaderSource.prelude) and common MSL built-ins.
    private static let metalGlobal = re(#"\b(PostIn|Src|Prev|Canvas|Image|postProcess|scatter|luma|read|write|sample|contains|mix|clamp|saturate|smoothstep|step|fract|floor|ceil|abs|min|max|sin|cos|tan|atan2|pow|exp|log|sqrt|rsqrt|length|distance|dot|cross|normalize|select|any|all|M_PI_F)\b"#)
    private static let metalNumber = re(#"(\b\d+(\.\d*)?|\.\d+)([eE][+-]?\d+)?[fFhHuU]?\b"#)
    private static let metalString = re(#""(?:[^"\\\n]|\\.)*""#)

    private static let comment = re(#"//[^\n]*|/\*[\s\S]*?\*/"#)

    func textStorage(_ textStorage: NSTextStorage,
                     didProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange,
                     changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        // Block comments and template strings span lines, so highlight the whole buffer.
        // Live-coding scripts are small (< ~1k lines); this stays well under a millisecond.
        highlight(textStorage)
    }

    func highlight(_ storage: NSTextStorage) {
        let full = NSRange(location: 0, length: storage.length)
        guard full.length > 0 else { return }
        let s = storage.string
        storage.setAttributes(baseAttributes, range: full)
        // Later rules win: strings and comments override keywords inside them.
        switch language {
        case .javascript:
            apply(Self.jsGlobal, theme.global, s, storage)
            apply(Self.jsKeyword, theme.keyword, s, storage)
            apply(Self.jsNumber, theme.number, s, storage)
            apply(Self.jsString, theme.string, s, storage)
        case .metal:
            apply(Self.metalGlobal, theme.global, s, storage)
            apply(Self.metalType, theme.type, s, storage)
            apply(Self.metalKeyword, theme.keyword, s, storage)
            apply(Self.metalNumber, theme.number, s, storage)
            apply(Self.metalString, theme.string, s, storage)
        }
        apply(Self.comment, theme.comment, s, storage)
    }

    private func apply(_ regex: NSRegularExpression, _ color: NSColor, _ s: String, _ storage: NSTextStorage) {
        regex.enumerateMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length)) { match, _, _ in
            if let range = match?.range { storage.addAttribute(.foregroundColor, value: textColor(color), range: range) }
        }
    }
}
