//
//  PostProcessShaderCompiler.swift
//  HyperobjectsMacOS
//
//  Compiles the live-coded post-process shader, test-runs it on its own command queue and
//  encodes it into a frame. The encode code is shared by the test run and MetalRenderer, so
//  the test exercises exactly what the render loop will run.
//
//  compile/testRun block: call them off the main thread.
//

import Foundation
import Metal

extension LiveCodeError: Error {}

/// A compiled, tested post-process shader. Shared by all render views (one MTLDevice).
final class PostProcessProgram {
    private static let idLock = NSLock()
    private static var nextID: UInt64 = 0

    let id: UInt64
    let scatter: MTLComputePipelineState?
    let postProcess: MTLComputePipelineState
    let userSource: String

    var hasScatter: Bool { scatter != nil }

    init(scatter: MTLComputePipelineState?, postProcess: MTLComputePipelineState, userSource: String) {
        Self.idLock.lock()
        Self.nextID &+= 1
        id = Self.nextID
        Self.idLock.unlock()
        self.scatter = scatter
        self.postProcess = postProcess
        self.userSource = userSource
    }
}

/// Textures of the post-process chain for one output size.
final class PostProcessTextures {
    /// Chromatic aberration output = shader input (bgra8, like the drawable).
    let source: MTLTexture
    let canvas: MTLTexture
    /// Ping-pong pair: one is this frame's output, the other the previous frame (`prev`).
    let outputs: [MTLTexture]
    let width: Int
    let height: Int
    /// Program whose scatter output the canvas currently holds (render thread only).
    var canvasProgramID: UInt64?
    /// Set on creation: the canvas and outputs hold undefined data until cleared.
    var needsInitialClear = true

    init?(device: MTLDevice, width: Int, height: Int) {
        func make(_ format: MTLPixelFormat, _ usage: MTLTextureUsage, _ label: String) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            d.usage = usage
            d.storageMode = .private
            let t = device.makeTexture(descriptor: d)
            t?.label = label
            return t
        }
        let readWrite: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]
        guard width > 0, height > 0,
              let source = make(.bgra8Unorm, [.shaderRead, .renderTarget], "LivePost.source"),
              let canvas = make(.rgba16Float, readWrite, "LivePost.canvas"),
              let outA = make(.rgba16Float, readWrite, "LivePost.outputA"),
              let outB = make(.rgba16Float, readWrite, "LivePost.outputB") else { return nil }
        self.source = source
        self.canvas = canvas
        self.outputs = [outA, outB]
        self.width = width
        self.height = height
    }
}

struct PostProcessCompileResult {
    var program: PostProcessProgram
    var compileMs: Double
    var warnings: [String]
}

struct PostProcessTestRunResult {
    var gpuMs: Double
    var width: Int
    var height: Int
}

final class PostProcessShaderCompiler {
    /// Test-run GPU time above this gives a warning; above `rejectGPUMs` the shader is rejected.
    static let warnGPUMs = 8.0
    static let rejectGPUMs = 50.0
    static let testRunTimeout: TimeInterval = 2.0
    /// Encoder label prefix; the runtime watchdog looks for it in command buffer errors.
    static let encoderLabelPrefix = "LivePost"

    let device: MTLDevice
    private let commandQueue: MTLCommandQueue

    init?(device: MTLDevice) {
        guard let queue = device.makeCommandQueue() else { return nil }
        queue.label = "PostProcessShaderCompiler"
        self.device = device
        self.commandQueue = queue
    }

    // MARK: Compile

    func compile(_ userSource: String, loopLimit: Int) -> Result<PostProcessCompileResult, LiveCodeError> {
        if let error = PostProcessShaderSource.precheck(userSource) { return .failure(error) }
        guard device.readWriteTextureSupport == .tier2 else {
            return .failure(LiveCodeError(message: "This GPU does not support the read-write textures the canvas needs.", line: nil))
        }

        let assembled = PostProcessShaderSource.assemble(userSource: userSource, loopLimit: loopLimit)
        let options = MTLCompileOptions()
        options.languageVersion = .version3_1
        options.mathMode = .fast

        let start = CFAbsoluteTimeGetCurrent()
        var library: MTLLibrary?
        var log: String?
        let done = DispatchSemaphore(value: 0)
        // The completion-handler variant also reports warnings for a library that compiled.
        device.makeLibrary(source: assembled.source, options: options) { lib, error in
            library = lib
            log = error.map(Self.compilerLog)
            done.signal()
        }
        done.wait()
        let compileMs = (CFAbsoluteTimeGetCurrent() - start) * 1000

        guard let library else {
            return .failure(PostProcessShaderSource.liveCodeError(fromCompilerLog: log ?? "Compilation failed"))
        }
        guard let postProcessFunction = library.makeFunction(name: PostProcessShaderSource.postProcessFunctionName) else {
            return .failure(LiveCodeError(message: "postProcess must be declared as: \(PostProcessShaderSource.postProcessSignature)", line: nil))
        }
        do {
            let postProcess = try device.makeComputePipelineState(function: postProcessFunction)
            var scatter: MTLComputePipelineState?
            if assembled.hasScatter {
                guard let scatterFunction = library.makeFunction(name: PostProcessShaderSource.scatterFunctionName) else {
                    return .failure(LiveCodeError(message: "scatter must be declared as: \(PostProcessShaderSource.scatterSignature)", line: nil))
                }
                scatter = try device.makeComputePipelineState(function: scatterFunction)
            }
            let program = PostProcessProgram(scatter: scatter, postProcess: postProcess, userSource: userSource)
            let warnings = log.map(PostProcessShaderSource.userWarnings) ?? []
            return .success(PostProcessCompileResult(program: program, compileMs: compileMs, warnings: warnings))
        } catch {
            return .failure(LiveCodeError(message: "Could not create the compute pipeline: \(error.localizedDescription)", line: nil))
        }
    }

    private static func compilerLog(_ error: Error) -> String {
        let ns = error as NSError
        return (ns.userInfo[NSLocalizedDescriptionKey] as? String) ?? ns.localizedDescription
    }

    // MARK: Test run

    /// Runs `program` twice on `input` (a warm-up and a timed run) on this compiler's own
    /// command queue. Fails on a GPU error, on a run longer than `testRunTimeout`, or when the
    /// GPU time is over `rejectGPUMs`.
    func testRun(_ program: PostProcessProgram, input: MTLTexture) -> Result<PostProcessTestRunResult, LiveCodeError> {
        guard let textures = PostProcessTextures(device: device, width: input.width, height: input.height) else {
            return .failure(LiveCodeError(message: "Could not allocate textures for the test run.", line: nil))
        }
        var gpuMs = 0.0
        for pass in 0..<2 {
            var uniforms = PostProcessUniforms()
            uniforms.size = SIMD2<Int32>(Int32(input.width), Int32(input.height))
            uniforms.frame = UInt32(pass)
            switch run(program, input: input, textures: textures, prevIndex: pass % 2, uniforms: uniforms) {
            case .failure(let error): return .failure(error)
            case .success(let ms): gpuMs = ms
            }
        }
        if gpuMs > Self.rejectGPUMs {
            return .failure(LiveCodeError(
                message: String(format: "Too slow: the test run took %.1f ms of GPU time at %d×%d (limit %.0f ms).",
                                gpuMs, input.width, input.height, Self.rejectGPUMs),
                line: nil))
        }
        return .success(PostProcessTestRunResult(gpuMs: gpuMs, width: input.width, height: input.height))
    }

    /// One frame of the shader on `input`; the output lands in `textures.outputs[1 - prevIndex]`.
    /// Returns the GPU time in ms.
    func run(_ program: PostProcessProgram, input: MTLTexture, textures: PostProcessTextures,
             prevIndex: Int, uniforms: PostProcessUniforms) -> Result<Double, LiveCodeError> {
        let descriptor = MTLCommandBufferDescriptor()
        descriptor.errorOptions = .encoderExecutionStatus
        guard let commandBuffer = commandQueue.makeCommandBuffer(descriptor: descriptor) else {
            return .failure(LiveCodeError(message: "Could not create a command buffer for the test run.", line: nil))
        }
        commandBuffer.label = "LivePost.testRun"
        if textures.needsInitialClear {
            Self.clear([textures.canvas] + textures.outputs, commandBuffer: commandBuffer)
            textures.needsInitialClear = false
        }
        var u = uniforms
        Self.encode(program, commandBuffer: commandBuffer, source: input, canvas: textures.canvas,
                    prev: textures.outputs[prevIndex], output: textures.outputs[1 - prevIndex],
                    uniforms: &u, clearCanvas: true)
        let done = DispatchSemaphore(value: 0)
        commandBuffer.addCompletedHandler { _ in done.signal() }
        commandBuffer.commit()
        if done.wait(timeout: .now() + Self.testRunTimeout) == .timedOut {
            return .failure(LiveCodeError(
                message: String(format: "The test run did not finish within %.0f s (endless or very long loop?).", Self.testRunTimeout),
                line: nil))
        }
        if commandBuffer.status == .error {
            let reason = commandBuffer.error?.localizedDescription ?? "unknown GPU error"
            return .failure(LiveCodeError(message: "GPU error in the test run: \(reason)", line: nil))
        }
        return .success((commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000)
    }

    /// A horizontal brightness ramp with some vertical variation, used for the test run when no
    /// rendered frame is available.
    func makeTestImage(width: Int, height: Int) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead]
        d.storageMode = .managed
        guard let texture = device.makeTexture(descriptor: d) else { return nil }
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let v = Double(x) / Double(max(width - 1, 1))
                let w = 0.5 + 0.5 * sin(Double(y) * 0.05)
                let i = (y * width + x) * 4
                pixels[i] = UInt8(v * 255)                 // b
                pixels[i + 1] = UInt8(v * (0.5 + 0.5 * w) * 255) // g
                pixels[i + 2] = UInt8(v * 255)             // r
            }
        }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: pixels, bytesPerRow: width * 4)
        return texture
    }

    // MARK: Encoding (shared with MetalRenderer)

    /// Clears textures to (0, 0, 0, 0) with an empty render pass.
    static func clear(_ textures: [MTLTexture], commandBuffer: MTLCommandBuffer) {
        for texture in textures {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            pass.colorAttachments[0].storeAction = .store
            let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass)
            encoder?.label = "\(encoderLabelPrefix).clear"
            encoder?.endEncoding()
        }
    }

    /// Encodes [canvas clear] → [scatter] → postProcess. Separate encoders, so Metal orders
    /// the passes and everything scatter wrote is visible to postProcess.
    static func encode(_ program: PostProcessProgram, commandBuffer: MTLCommandBuffer,
                       source: MTLTexture, canvas: MTLTexture, prev: MTLTexture, output: MTLTexture,
                       uniforms: inout PostProcessUniforms, clearCanvas: Bool) {
        if clearCanvas {
            clear([canvas], commandBuffer: commandBuffer)
        }
        let grid = MTLSize(width: output.width, height: output.height, depth: 1)
        if let scatter = program.scatter, let encoder = commandBuffer.makeComputeCommandEncoder() {
            encoder.label = "\(encoderLabelPrefix).scatter"
            encoder.setComputePipelineState(scatter)
            encoder.setTexture(source, index: 0)
            encoder.setTexture(canvas, index: 1)
            encoder.setBytes(&uniforms, length: MemoryLayout<PostProcessUniforms>.stride, index: 0)
            encoder.dispatchThreads(grid, threadsPerThreadgroup: threadgroupSize(scatter))
            encoder.endEncoding()
        }
        if let encoder = commandBuffer.makeComputeCommandEncoder() {
            encoder.label = "\(encoderLabelPrefix).postProcess"
            encoder.setComputePipelineState(program.postProcess)
            encoder.setTexture(source, index: 0)
            encoder.setTexture(canvas, index: 1)
            encoder.setTexture(prev, index: 2)
            encoder.setTexture(output, index: 3)
            encoder.setBytes(&uniforms, length: MemoryLayout<PostProcessUniforms>.stride, index: 0)
            encoder.dispatchThreads(grid, threadsPerThreadgroup: threadgroupSize(program.postProcess))
            encoder.endEncoding()
        }
    }

    static func threadgroupSize(_ pso: MTLComputePipelineState) -> MTLSize {
        let width = max(1, min(pso.threadExecutionWidth, pso.maxTotalThreadsPerThreadgroup))
        let height = max(1, min(pso.maxTotalThreadsPerThreadgroup / width, 16))
        return MTLSize(width: width, height: height, depth: 1)
    }

    /// Runtime watchdog: a message when a failed frame's error came from the post-process
    /// encoders (or carries no encoder information while the shader was running), else nil.
    static func postProcessFault(in commandBuffer: MTLCommandBuffer) -> String? {
        guard commandBuffer.status == .error else { return nil }
        let error = commandBuffer.error as NSError?
        let infos = error?.userInfo[MTLCommandBufferEncoderInfoErrorKey] as? [MTLCommandBufferEncoderInfo] ?? []
        let faulted = infos.filter { $0.errorState == .faulted }
        if !faulted.isEmpty && !faulted.contains(where: { $0.label.hasPrefix(encoderLabelPrefix) }) {
            return nil
        }
        let reason = error?.localizedDescription ?? "unknown GPU error"
        return "GPU error while running the shader (\(reason)). The shader is bypassed; fix it and save to turn it back on."
    }
}
