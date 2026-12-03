//
//  PostProcessShaderSource.swift
//  HyperobjectsMacOS
//
//  The live-coded post-process shader: the prelude and generated kernels wrapped around the
//  user's code, the built-in examples, and the mapping of compiler output back to the user's
//  lines.
//
//  The user writes
//      float4 postProcess(PostIn in, Src src, Canvas canvas, Prev prev)   (required)
//      void scatter(PostIn in, Src src, Canvas canvas)                    (optional)
//  The generated kernels do the bounds checks, call these functions and write the output, so
//  user code never gets a raw texture write or a raw device buffer.
//

import Foundation

struct AssembledPostProcessShader: Equatable {
    var source: String
    var hasScatter: Bool
}

/// A compiler message in the user's code (`line` is 1-based), or in the code around it.
struct PostProcessDiagnostic: Equatable {
    enum Severity: Equatable { case error, warning }
    enum Origin: Equatable { case user, generated, prelude }

    var severity: Severity
    var origin: Origin
    var line: Int
    var column: Int
    var message: String
}

enum PostProcessShaderSource {
    /// File name given to the user's code with `#line`, so compiler messages point at it.
    static let userFileName = "shader"
    static let generatedFileName = "generated"
    static let scatterFunctionName = "lc_scatter"
    static let postProcessFunctionName = "lc_postProcess"

    static let defaultLoopLimit = 8192
    static let loopLimitRange = 1...10_000_000

    static let postProcessSignature = "float4 postProcess(PostIn in, Src src, Canvas canvas, Prev prev)"
    static let scatterSignature = "void scatter(PostIn in, Src src, Canvas canvas)"

    // MARK: Prelude

    /// Everything before the user's code. `PostProcessUniforms` must match definitions.h.
    static let prelude = """
    #include <metal_stdlib>
    using namespace metal;

    struct PostProcessUniforms {
        int2 size;
        float time;
        uint frame;
        float audio;
        float audioSmoothed;
        float params[16];
        float knobs[8];
        float pads[8];
    };

    struct PostIn {
        int2 px;            // this pixel, (0, 0) is the top left
        float2 uv;          // 0...1, at pixel centres
        int2 size;          // output size in pixels
        float time;         // seconds, same clock as JS inputState.time
        uint frame;         // frames rendered by this view
        float audio;        // processed audio amplitude (JS inputState.audioAmplitude)
        float audioSmoothed;// smoothed input volume
        float params[16];   // JS outputState.shaderParams
        float knobs[8];     // MIDI CC 1-8, 0...1
        float pads[8];      // MIDI pads (notes 36-43), envelope 0...1
    };

    // Read-only image: the input (src) or the previous frame's output (prev).
    // Reads outside the image are clamped to the edge.
    struct Image {
        texture2d<float, access::sample> tex;
        int2 size;
        float4 read(int2 p) const { return tex.read(uint2(clamp(p, int2(0), size - 1))); }
        float4 read(uint2 p) const { return read(int2(p)); }
        float4 read(int x, int y) const { return read(int2(x, y)); }
        float4 sample(float2 uv) const {
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
            return tex.sample(s, uv);
        }
    };
    typedef Image Src;
    typedef Image Prev;

    // Cleared to (0, 0, 0, 0) every frame. scatter can write any pixel; postProcess reads what
    // scatter wrote (writes in postProcess are ignored). Writes outside the image are ignored.
    struct Canvas {
        texture2d<float, access::read_write> tex;
        int2 size;
        bool writable;
        bool contains(int2 p) const { return all(p >= 0) && all(p < size); }
        float4 read(int2 p) const { return tex.read(uint2(clamp(p, int2(0), size - 1))); }
        float4 read(uint2 p) const { return read(int2(p)); }
        float4 read(int x, int y) const { return read(int2(x, y)); }
        void write(int2 p, float4 c) const { if (writable && contains(p)) { tex.write(c, uint2(p)); } }
        void write(uint2 p, float4 c) const { write(int2(p), c); }
        void write(int x, int y, float4 c) const { write(int2(x, y), c); }
    };

    inline float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }
    """

    /// Loop guard: every `for` and `while` in the user's code stops after `limit` iterations.
    /// `while (c)` becomes `for (; (c);)`, which then gets the guard of the `for` macro.
    /// `do … while` cannot be rewritten this way and is rejected before compiling.
    static func loopGuard(limit: Int) -> String {
        """
        #define LC_LOOP_LIMIT \(clampedLoopLimit(limit))u
        #define while(c) for (; (c);)
        #define for(...) for (uint _lcg = 0, _lco = 1; _lco; _lco = 0) for (__VA_ARGS__) if (++_lcg > LC_LOOP_LIMIT) break; else
        """
    }

    static func clampedLoopLimit(_ limit: Int) -> Int {
        min(max(limit, loopLimitRange.lowerBound), loopLimitRange.upperBound)
    }

    // MARK: Generated kernels

    private static let generatedCommon = """
    static Image lc_image(texture2d<float, access::sample> t) {
        return Image{t, int2(t.get_width(), t.get_height())};
    }

    static PostIn lc_makeIn(constant PostProcessUniforms& u, uint2 gid, int2 size) {
        PostIn in;
        in.px = int2(gid);
        in.uv = (float2(gid) + 0.5) / float2(size);
        in.size = size;
        in.time = u.time;
        in.frame = u.frame;
        in.audio = u.audio;
        in.audioSmoothed = u.audioSmoothed;
        for (int i = 0; i < 16; i++) { in.params[i] = u.params[i]; }
        for (int i = 0; i < 8; i++) { in.knobs[i] = u.knobs[i]; in.pads[i] = u.pads[i]; }
        return in;
    }
    """

    private static let generatedScatterKernel = """
    kernel void lc_scatter(texture2d<float, access::sample> srcTex [[texture(0)]],
                           texture2d<float, access::read_write> canvasTex [[texture(1)]],
                           constant PostProcessUniforms& u [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
        int2 size = int2(canvasTex.get_width(), canvasTex.get_height());
        if (any(int2(gid) >= size)) { return; }
        scatter(lc_makeIn(u, gid, size), lc_image(srcTex), Canvas{canvasTex, size, true});
    }
    """

    private static let generatedPostProcessKernel = """
    kernel void lc_postProcess(texture2d<float, access::sample> srcTex [[texture(0)]],
                               texture2d<float, access::read_write> canvasTex [[texture(1)]],
                               texture2d<float, access::sample> prevTex [[texture(2)]],
                               texture2d<float, access::write> outTex [[texture(3)]],
                               constant PostProcessUniforms& u [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
        int2 size = int2(outTex.get_width(), outTex.get_height());
        if (any(int2(gid) >= size)) { return; }
        Canvas canvas = Canvas{canvasTex, int2(canvasTex.get_width(), canvasTex.get_height()), false};
        float4 c = postProcess(lc_makeIn(u, gid, size), lc_image(srcTex), canvas, lc_image(prevTex));
        c = select(c, float4(0.0), isnan(c) || isinf(c));
        c = clamp(c, float4(-65504.0), float4(65504.0));
        outTex.write(c, gid);
    }
    """

    // MARK: Assembly

    static func assemble(userSource: String, loopLimit: Int = defaultLoopLimit) -> AssembledPostProcessShader {
        let hasScatter = definesScatter(userSource)
        var parts = [
            prelude,
            loopGuard(limit: loopLimit),
            "#line 1 \"\(userFileName)\"",
            userSource,
            "",
            "#undef for",
            "#undef while",
            "#line 1 \"\(generatedFileName)\"",
            generatedCommon,
        ]
        if hasScatter { parts.append(generatedScatterKernel) }
        parts.append(generatedPostProcessKernel)
        return AssembledPostProcessShader(source: parts.joined(separator: "\n") + "\n", hasScatter: hasScatter)
    }

    /// True when the user's code (outside comments) defines `void scatter(`.
    static func definesScatter(_ userSource: String) -> Bool {
        strippingComments(userSource).range(of: #"\bvoid\s+scatter\s*\("#, options: .regularExpression) != nil
    }

    /// Checks done before compiling. Returns an error for `do … while`, which the loop guard
    /// cannot handle (the compiler would only say "expected 'while' in do/while loop").
    static func precheck(_ userSource: String) -> LiveCodeError? {
        let stripped = strippingComments(userSource)
        guard let range = stripped.range(of: #"\bdo\b"#, options: .regularExpression) else { return nil }
        let line = stripped[..<range.lowerBound].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
        return LiveCodeError(
            message: "do … while loops are not supported (the loop guard rewrites for and while). Use while (…) { … } instead.",
            line: line)
    }

    /// Replaces `//` and `/* */` comments with spaces, keeping newlines so offsets and line
    /// numbers stay the same.
    static func strippingComments(_ source: String) -> String {
        var result = ""
        result.reserveCapacity(source.count)
        var chars = Array(source)[...]
        var inLine = false
        var inBlock = false
        while let c = chars.first {
            chars = chars.dropFirst()
            let next = chars.first
            if inLine {
                if c == "\n" { inLine = false; result.append(c) } else { result.append(" ") }
            } else if inBlock {
                if c == "*" && next == "/" {
                    inBlock = false
                    chars = chars.dropFirst()
                    result.append("  ")
                } else {
                    result.append(c == "\n" ? "\n" : " ")
                }
            } else if c == "/" && next == "/" {
                inLine = true
                chars = chars.dropFirst()
                result.append("  ")
            } else if c == "/" && next == "*" {
                inBlock = true
                chars = chars.dropFirst()
                result.append("  ")
            } else {
                result.append(c)
            }
        }
        return result
    }

    // MARK: Compiler output

    /// Parses `file:line:col: error|warning: message` lines from the Metal compiler log.
    static func diagnostics(fromCompilerLog log: String) -> [PostProcessDiagnostic] {
        let pattern = #"^(\S+?):(\d+):(\d+): (error|warning): (.*)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else { return [] }
        let ns = log as NSString
        return regex.matches(in: log, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let file = ns.substring(with: match.range(at: 1))
            guard let line = Int(ns.substring(with: match.range(at: 2))),
                  let column = Int(ns.substring(with: match.range(at: 3))) else { return nil }
            let origin: PostProcessDiagnostic.Origin
            switch file {
            case userFileName: origin = .user
            case generatedFileName: origin = .generated
            default: origin = .prelude
            }
            return PostProcessDiagnostic(
                severity: ns.substring(with: match.range(at: 4)) == "error" ? .error : .warning,
                origin: origin,
                line: line,
                column: column,
                message: ns.substring(with: match.range(at: 5)))
        }
    }

    /// The error shown in the overlay for a failed compile: the first error in the user's
    /// code, otherwise an explanation of an error in the generated code.
    static func liveCodeError(fromCompilerLog log: String) -> LiveCodeError {
        let errors = diagnostics(fromCompilerLog: log).filter { $0.severity == .error }
        let more = errors.count > 1 ? " (+\(errors.count - 1) more)" : ""
        if let first = errors.first(where: { $0.origin == .user }) {
            return LiveCodeError(message: first.message + more, line: first.line)
        }
        if let first = errors.first {
            if first.message.contains("'postProcess'") {
                return LiveCodeError(message: "postProcess must be declared as: \(postProcessSignature)", line: nil)
            }
            if first.message.contains("'scatter'") {
                return LiveCodeError(message: "scatter must be declared as: \(scatterSignature)", line: nil)
            }
            return LiveCodeError(
                message: "Error in the code generated after yours (often a missing } or ;): \(first.message)\(more)",
                line: nil)
        }
        let firstLine = log.split(separator: "\n").first.map(String.init) ?? "Compilation failed"
        return LiveCodeError(message: firstLine, line: nil)
    }

    /// Warnings in the user's code, for the report panel.
    static func userWarnings(fromCompilerLog log: String) -> [String] {
        diagnostics(fromCompilerLog: log)
            .filter { $0.severity == .warning && $0.origin == .user }
            .map { "line \($0.line): warning: \($0.message)" }
    }

    // MARK: Examples

    enum Example: String, CaseIterable, Identifiable {
        case passthrough = "Passthrough"
        case redBrightnessBand = "Red brightness band"
        case redRows = "Red rows"
        case redBlueRows = "Red/blue rows"

        var id: String { rawValue }

        var source: String {
            switch self {
            case .passthrough: return PostProcessShaderSource.passthroughSource
            case .redBrightnessBand: return PostProcessShaderSource.redBrightnessBandSource
            case .redRows: return PostProcessShaderSource.redRowsSource
            case .redBlueRows: return PostProcessShaderSource.redBlueRowsSource
            }
        }
    }

    // The example sources are kept free of comments: they appear as-is in the editor.

    static let passthroughSource = """
    float4 postProcess(PostIn in, Src src, Canvas canvas, Prev prev) {
        return src.read(in.px);
    }

    """

    static let redBrightnessBandSource = """
    float4 postProcess(PostIn in, Src src, Canvas canvas, Prev prev) {
        float4 c = src.read(in.px);
        float l = luma(c.rgb);
        if (l >= 0.05 && l <= 0.1) return float4(1, 0, 0, 1);
        return c;
    }

    """

    static let redRowsSource = """
    constant float4 RED = float4(1, 0, 0, 1);

    void scatter(PostIn in, Src src, Canvas canvas) {
        float l = luma(src.read(in.px).rgb);
        if (l >= 0.05 && l <= 0.1) {
            for (int x = 0; x < in.size.x; x++)
                canvas.write(int2(x, in.px.y), RED);
        }
    }

    float4 postProcess(PostIn in, Src src, Canvas canvas, Prev prev) {
        float4 marked = canvas.read(in.px);
        if (marked.a > 0) return marked;
        return src.read(in.px);
    }

    """

    static let redBlueRowsSource = """
    constant float4 RED = float4(1, 0, 0, 1);
    constant float4 BLUE = float4(0, 0, 1, 1);

    bool inBand(float4 c) {
        float l = luma(c.rgb);
        return l >= 0.05 && l <= 0.1;
    }

    void scatter(PostIn in, Src src, Canvas canvas) {
        if (!inBand(src.read(in.px))) return;
        for (int x = 0; x < in.px.x; x++)
            if (inBand(src.read(x, in.px.y))) return;
        for (int x = 0; x < in.size.x; x++)
            if (x != in.px.x)
                canvas.write(x, in.px.y, x < in.px.x ? RED : BLUE);
    }

    float4 postProcess(PostIn in, Src src, Canvas canvas, Prev prev) {
        float4 marked = canvas.read(in.px);
        if (marked.a > 0) return marked;
        return src.read(in.px);
    }

    """
}
