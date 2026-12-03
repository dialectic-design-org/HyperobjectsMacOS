//
//  PostProcessShaderManager.swift
//  HyperobjectsMacOS
//
//  Owns the running post-process shader: compiles and tests new versions off the main
//  thread, hands the current program and its inputs to the render views, and switches the
//  shader to passthrough when a render view reports a GPU fault in it.
//
//  Threading: @Published properties are main thread only. Everything the render thread
//  reads (program, inputs, capture request) is behind `lock`.
//

import Foundation
import Metal
import SwiftUI

/// `outputState.shaderParams` from the JS script: up to 16 numbers, read by the shader as
/// `in.params[0...15]`. Replaced as a whole after every script run, so values the script no
/// longer returns fall back to 0. Written on main, read on the render thread.
final class PostProcessScriptParams {
    static let key = "shaderParams"
    static let count = Int(POST_PROCESS_PARAM_COUNT)

    private let lock = NSLock()
    private var values = [Float](repeating: 0, count: PostProcessScriptParams.count)

    func apply(from outputState: [String: StateValue]) {
        let next = Self.parse(outputState[Self.key])
        lock.lock(); values = next; lock.unlock()
    }

    func clear() {
        lock.lock(); values = [Float](repeating: 0, count: Self.count); lock.unlock()
    }

    func current() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        return values
    }

    /// A number or an array of numbers. Extra entries are dropped; non-numbers, NaN and
    /// infinities become 0.
    static func parse(_ value: StateValue?) -> [Float] {
        let numbers: [Double]
        switch value?.value {
        case .float(let d)?: numbers = [d]
        case .floatArray(let a)?: numbers = a
        // JS arrays of exactly 3 or 4 numbers arrive as vectors.
        case .vector3(let v)?: numbers = [v.x, v.y, v.z]
        case .vector4(let v)?: numbers = [v.x, v.y, v.z, v.w]
        case .array(let items)?:
            numbers = items.map { item in
                if case .float(let d) = item { return d }
                return 0
            }
        default: numbers = []
        }
        var result = [Float](repeating: 0, count: count)
        for (index, d) in numbers.prefix(count).enumerated()
        where d.isFinite && abs(d) <= Double(Float.greatestFiniteMagnitude) {
            result[index] = Float(d)
        }
        return result
    }
}

/// A test run asks a render view for its current frame; the render view copies it on the GPU
/// and hands it over when that frame's command buffer completes.
final class PostProcessFrameCapture {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var texture: MTLTexture?
    private var fulfilled = false

    func fulfil(_ texture: MTLTexture?) {
        lock.lock()
        guard !fulfilled else { lock.unlock(); return }
        fulfilled = true
        self.texture = texture
        lock.unlock()
        semaphore.signal()
    }

    /// Blocks up to `timeout`; nil when no frame arrived.
    func wait(timeout: TimeInterval) -> MTLTexture? {
        _ = semaphore.wait(timeout: .now() + timeout)
        lock.lock(); defer { lock.unlock() }
        return texture
    }
}

final class PostProcessShaderManager: ObservableObject {
    // MARK: Main thread (views)
    @Published private(set) var isCompiling = false
    @Published private(set) var hasProgram = false
    /// One-line status, e.g. "compiled 60 ms · GPU 0.4 ms @ 1920×1080".
    @Published private(set) var statusText = "No shader loaded"
    /// Compile / test-run report, shown in the shader editor's console panel.
    @Published private(set) var reportLines: [String] = []
    /// Set when the running shader faulted on the GPU and was switched to passthrough.
    @Published private(set) var runtimeFault: String?

    let scriptParams = PostProcessScriptParams()
    let compiler: PostProcessShaderCompiler?
    /// How long a test run waits for a render view to hand over its current frame before it
    /// falls back to a generated test image.
    var captureTimeout: TimeInterval = 0.25

    // MARK: Shared with the render thread (lock)
    private let lock = NSLock()
    private var program: PostProcessProgram?
    private var bypassedProgramID: UInt64?
    private var time: Double = 0
    private var audio: Float = 0
    private var audioSmoothed: Float = 0
    private var midi: MIDIControlState?
    private var outputWidth = 1920
    private var outputHeight = 1080
    private var captureRequest: PostProcessFrameCapture?

    private let workQueue = DispatchQueue(label: "PostProcessShaderManager", qos: .userInitiated)
    private var pendingEvaluations = 0

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        compiler = device.flatMap { PostProcessShaderCompiler(device: $0) }
    }

    // MARK: Evaluate / unload (main thread)

    /// Compiles and test-runs `source`; on success it replaces the running shader. On failure
    /// the running shader stays. `done` runs on main with nil or the error to show.
    func evaluate(_ source: String, loopLimit: Int, done: @escaping (LiveCodeError?) -> Void) {
        guard let compiler else {
            done(LiveCodeError(message: "Metal is not available on this Mac.", line: nil))
            return
        }
        pendingEvaluations += 1
        isCompiling = true
        let captureTimeout = self.captureTimeout
        workQueue.async { [weak self] in
            guard let self else { return }
            let outcome = self.compileAndTest(source, loopLimit: loopLimit, compiler: compiler, captureTimeout: captureTimeout)
            DispatchQueue.main.async {
                self.pendingEvaluations -= 1
                self.isCompiling = self.pendingEvaluations > 0
                switch outcome {
                case .success(let report):
                    self.lock.lock()
                    self.program = report.program
                    self.bypassedProgramID = nil
                    self.lock.unlock()
                    self.hasProgram = true
                    self.runtimeFault = nil
                    self.statusText = report.summary
                    self.reportLines = report.lines
                    done(nil)
                case .failure(let error):
                    let location = error.line.map { "line \($0): " } ?? ""
                    self.reportLines = ["Not applied: " + location + error.message]
                    done(error)
                }
            }
        }
    }

    /// Stops post-processing (the render views go back to drawing straight to the screen).
    func unload() {
        lock.lock()
        program = nil
        bypassedProgramID = nil
        lock.unlock()
        hasProgram = false
        runtimeFault = nil
        statusText = "No shader loaded"
        reportLines = []
    }

    private struct Report {
        var program: PostProcessProgram
        var summary: String
        var lines: [String]
    }

    /// Work queue.
    private func compileAndTest(_ source: String, loopLimit: Int, compiler: PostProcessShaderCompiler,
                                captureTimeout: TimeInterval) -> Result<Report, LiveCodeError> {
        let compiled: PostProcessCompileResult
        switch compiler.compile(source, loopLimit: loopLimit) {
        case .failure(let error): return .failure(error)
        case .success(let result): compiled = result
        }

        // Test on the frame a render view is showing; without one, on a generated image.
        let capture = PostProcessFrameCapture()
        lock.lock(); captureRequest = capture; lock.unlock()
        var input = capture.wait(timeout: captureTimeout)
        lock.lock()
        if captureRequest === capture { captureRequest = nil }
        let width = outputWidth, height = outputHeight
        lock.unlock()
        let usedFrame = input != nil
        if input == nil { input = compiler.makeTestImage(width: width, height: height) }
        guard let input else {
            return .failure(LiveCodeError(message: "Could not create a test image.", line: nil))
        }

        let tested: PostProcessTestRunResult
        switch compiler.testRun(compiled.program, input: input) {
        case .failure(let error): return .failure(error)
        case .success(let result): tested = result
        }

        let summary = String(format: "compiled %.0f ms · GPU %.2f ms @ %d×%d%@",
                             compiled.compileMs, tested.gpuMs, tested.width, tested.height,
                             usedFrame ? "" : " (test image)")
        var lines = [summary]
        if tested.gpuMs > PostProcessShaderCompiler.warnGPUMs {
            lines.append(String(format: "Warning: slow, %.1f ms of GPU time per frame (warning above %.0f ms).",
                                tested.gpuMs, PostProcessShaderCompiler.warnGPUMs))
        }
        lines.append(contentsOf: compiled.warnings)
        return .success(Report(program: compiled.program, summary: summary, lines: lines))
    }

    // MARK: Inputs

    /// Any thread (the JS timer sets it at 120 Hz).
    func setTime(_ seconds: Double) {
        lock.lock(); time = seconds; lock.unlock()
    }

    func setAudio(amplitude: Float, smoothed: Float) {
        lock.lock(); audio = amplitude; audioSmoothed = smoothed; lock.unlock()
    }

    func setMIDIControls(_ controls: MIDIControlState) {
        lock.lock(); midi = controls; lock.unlock()
    }

    // MARK: Render thread

    /// The shader to run this frame, or nil (none loaded, or bypassed after a GPU fault).
    func activeProgram() -> PostProcessProgram? {
        lock.lock(); defer { lock.unlock() }
        guard let program, program.id != bypassedProgramID else { return nil }
        return program
    }

    /// Called by a render view whose frame failed in the post-process encoders.
    func reportRuntimeFault(programID: UInt64, message: String) {
        lock.lock()
        guard program?.id == programID, bypassedProgramID != programID else { lock.unlock(); return }
        bypassedProgramID = programID
        lock.unlock()
        DispatchQueue.main.async {
            self.runtimeFault = message
            self.statusText = "Bypassed after a GPU error"
            self.reportLines = [message]
        }
    }

    func noteOutputSize(width: Int, height: Int) {
        lock.lock(); outputWidth = width; outputHeight = height; lock.unlock()
    }

    /// The pending frame request of a test run, taken by the first render view that asks.
    func takeCaptureRequest() -> PostProcessFrameCapture? {
        lock.lock(); defer { captureRequest = nil; lock.unlock() }
        return captureRequest
    }

    func makeUniforms(width: Int, height: Int, frame: UInt32) -> PostProcessUniforms {
        lock.lock()
        let time = self.time, audio = self.audio, audioSmoothed = self.audioSmoothed, midi = self.midi
        lock.unlock()

        var u = PostProcessUniforms()
        u.size = SIMD2<Int32>(Int32(width), Int32(height))
        u.time = Float(time)
        u.frame = frame
        u.audio = audio
        u.audioSmoothed = audioSmoothed
        let params = scriptParams.current()
        Self.fill(&u.params, with: params)
        if let midi {
            Self.fill(&u.knobs, with: MIDIControlState.defaultKnobControllers.map {
                Float(midi.ccValue(controller: $0, interpolate: true))
            })
            Self.fill(&u.pads, with: MIDIControlState.defaultPadNotes.map {
                Float(midi.noteEnvelope($0))
            })
        }
        return u
    }

    /// Copies `values` into a fixed-size C float array (imported as a tuple).
    private static func fill<T>(_ tuple: inout T, with values: [Float]) {
        withUnsafeMutableBytes(of: &tuple) { raw in
            let floats = raw.bindMemory(to: Float.self)
            for index in 0..<min(floats.count, values.count) {
                floats[index] = values[index]
            }
        }
    }
}

private struct PostProcessShaderManagerKey: EnvironmentKey {
    static let defaultValue: PostProcessShaderManager? = nil
}

extension EnvironmentValues {
    /// Plain reference for RenderView (not observed: it only passes it to the renderer).
    var postProcessManager: PostProcessShaderManager? {
        get { self[PostProcessShaderManagerKey.self] }
        set { self[PostProcessShaderManagerKey.self] = newValue }
    }
}
