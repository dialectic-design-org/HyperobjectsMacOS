//
//  PostProcessShaderTests.swift
//  HyperobjectsMacOSTests
//
//  The live-coded post-process shader: source assembly, compiler messages, the loop guard,
//  the examples on real pixels, and the manager's handling of failures and GPU faults.
//

import Testing
import Foundation
import AppKit
import Metal
@testable import HyperobjectsMacOS

struct PostProcessShaderTests {

    // MARK: Helpers

    private static let device = MTLCreateSystemDefaultDevice()!

    private func makeCompiler() -> PostProcessShaderCompiler {
        PostProcessShaderCompiler(device: Self.device)!
    }

    private func compile(_ source: String, loopLimit: Int = PostProcessShaderSource.defaultLoopLimit,
                         compiler: PostProcessShaderCompiler? = nil) -> Result<PostProcessCompileResult, LiveCodeError> {
        (compiler ?? makeCompiler()).compile(source, loopLimit: loopLimit)
    }

    private func program(_ source: String, loopLimit: Int = PostProcessShaderSource.defaultLoopLimit,
                         compiler: PostProcessShaderCompiler) throws -> PostProcessProgram {
        try compile(source, loopLimit: loopLimit, compiler: compiler).get().program
    }

    /// A bgra8 input texture; `gray` holds one byte per pixel, row by row.
    private func makeInput(width: Int, height: Int, gray: [UInt8]) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead]
        d.storageMode = .managed
        let texture = Self.device.makeTexture(descriptor: d)!
        var bytes: [UInt8] = []
        for value in gray { bytes += [value, value, value, 255] }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: bytes, bytesPerRow: width * 4)
        return texture
    }

    /// Reads an rgba16Float texture back to the CPU.
    private func readPixels(_ texture: MTLTexture) -> [SIMD4<Float>] {
        let bytesPerRow = texture.width * 8
        let buffer = Self.device.makeBuffer(length: bytesPerRow * texture.height, options: .storageModeShared)!
        let queue = Self.device.makeCommandQueue()!
        let commandBuffer = queue.makeCommandBuffer()!
        let blit = commandBuffer.makeBlitCommandEncoder()!
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                  to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: bytesPerRow * texture.height)
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        let halves = buffer.contents().bindMemory(to: UInt16.self, capacity: texture.width * texture.height * 4)
        return (0..<(texture.width * texture.height)).map { i in
            SIMD4<Float>(Self.float(halves[i * 4]), Self.float(halves[i * 4 + 1]),
                         Self.float(halves[i * 4 + 2]), Self.float(halves[i * 4 + 3]))
        }
    }

    /// IEEE 754 half -> Float (normal numbers and zero are enough here).
    private static func float(_ h: UInt16) -> Float {
        let sign: Float = (h & 0x8000) != 0 ? -1 : 1
        let exponent = Int((h >> 10) & 0x1F)
        let mantissa = Float(h & 0x3FF)
        if exponent == 0 { return sign * mantissa / 1024 * pow(2, -14) }
        return sign * (1 + mantissa / 1024) * pow(2, Float(exponent - 15))
    }

    private func uniforms(width: Int, height: Int) -> PostProcessUniforms {
        var u = PostProcessUniforms()
        u.size = SIMD2<Int32>(Int32(width), Int32(height))
        return u
    }

    /// Runs one frame and returns the output pixels.
    private func runFrame(_ program: PostProcessProgram, compiler: PostProcessShaderCompiler,
                          input: MTLTexture, textures: PostProcessTextures, prevIndex: Int = 0,
                          uniforms: PostProcessUniforms? = nil) throws -> [SIMD4<Float>] {
        let u = uniforms ?? self.uniforms(width: input.width, height: input.height)
        _ = try compiler.run(program, input: input, textures: textures, prevIndex: prevIndex, uniforms: u).get()
        return readPixels(textures.outputs[1 - prevIndex])
    }

    private func isClose(_ a: SIMD4<Float>, _ b: SIMD4<Float>, tolerance: Float = 0.002) -> Bool {
        (0..<4).allSatisfy { Swift.abs(a[$0] - b[$0]) <= tolerance }
    }

    private func gray(_ byte: UInt8) -> SIMD4<Float> {
        let v = Float(byte) / 255
        return SIMD4<Float>(v, v, v, 1)
    }

    private let red = SIMD4<Float>(1, 0, 0, 1)

    // MARK: Source and compiler messages

    @Test func compileErrorsPointAtTheUsersLine() {
        let source = """
        float4 postProcess(PostIn in, Src src, Canvas canvas, Prev prev) {
            float4 c = src.read(in.px);
            return c + undefinedThing;
        }
        """
        guard case .failure(let error) = compile(source) else {
            Issue.record("expected a compile error"); return
        }
        #expect(error.line == 3)
        #expect(error.message.contains("undefinedThing"))
    }

    @Test func doWhileIsRejectedWithAClearMessageBeforeCompiling() {
        let source = """
        float4 postProcess(PostIn in, Src src, Canvas canvas, Prev prev) {
            // a do in a comment is fine
            int i = 0;
            do { i++; } while (i < 3);
            return src.read(in.px);
        }
        """
        let error = PostProcessShaderSource.precheck(source)
        #expect(error?.line == 4)
        #expect(error?.message.contains("do … while") == true)
    }

    @Test func wrongOrMissingPostProcessExplainsTheExpectedDeclaration() {
        let wrongSignature = "float4 postProcess(PostIn in, Src src) { return src.read(in.px); }"
        guard case .failure(let wrong) = compile(wrongSignature) else {
            Issue.record("expected a compile error"); return
        }
        #expect(wrong.message.contains(PostProcessShaderSource.postProcessSignature))

        guard case .failure(let missing) = compile("float4 something() { return float4(0); }") else {
            Issue.record("expected a compile error"); return
        }
        #expect(missing.message.contains(PostProcessShaderSource.postProcessSignature))
    }

    @Test func scatterIsOnlyGeneratedWhenDefinedOutsideComments() {
        #expect(PostProcessShaderSource.definesScatter(PostProcessShaderSource.redRowsSource))
        #expect(!PostProcessShaderSource.definesScatter(PostProcessShaderSource.redBrightnessBandSource))
        #expect(!PostProcessShaderSource.definesScatter("// void scatter(PostIn in)\n/* void scatter( */"))
    }

    @Test func compilerLogParsingKeepsFileLineAndSeverity() {
        let log = """
        Compilation failed:

        shader:12:36: error: use of undeclared identifier 'x'
        shader:3:5: warning: unused variable 'y'
        generated:18:16: error: no matching function for call to 'postProcess'
        """
        let diagnostics = PostProcessShaderSource.diagnostics(fromCompilerLog: log)
        #expect(diagnostics.count == 3)
        #expect(diagnostics[0] == PostProcessDiagnostic(severity: .error, origin: .user, line: 12, column: 36,
                                                        message: "use of undeclared identifier 'x'"))
        #expect(diagnostics[1].severity == .warning)
        #expect(diagnostics[2].origin == .generated)
        let error = PostProcessShaderSource.liveCodeError(fromCompilerLog: log)
        #expect(error.line == 12)
        #expect(error.message == "use of undeclared identifier 'x' (+1 more)")
    }

    @Test func uniformsLayoutMatchesTheShader() throws {
        let assembled = PostProcessShaderSource.assemble(userSource: PostProcessShaderSource.passthroughSource)
        let library = try Self.device.makeLibrary(source: assembled.source, options: nil)
        let function = try #require(library.makeFunction(name: PostProcessShaderSource.postProcessFunctionName))
        var reflection: MTLComputePipelineReflection?
        _ = try Self.device.makeComputePipelineState(function: function, options: [.bindingInfo], reflection: &reflection)
        let binding = reflection?.bindings.first { $0.type == .buffer && $0.index == 0 } as? MTLBufferBinding
        #expect(binding?.bufferDataSize == MemoryLayout<PostProcessUniforms>.stride)
    }

    // MARK: Examples on real pixels

    @Test func examplesCompileAndPassTheTestRun() throws {
        let compiler = makeCompiler()
        let input = try #require(compiler.makeTestImage(width: 128, height: 64))
        for example in PostProcessShaderSource.Example.allCases {
            let program = try program(example.source, compiler: compiler)
            #expect(program.hasScatter == (example == .redRows || example == .redBlueRows))
            let result = compiler.testRun(program, input: input)
            if case .failure(let error) = result {
                Issue.record("\(example.rawValue): \(error.message)")
            }
        }
    }

    @Test func passthroughOutputsTheInput() throws {
        let compiler = makeCompiler()
        let program = try program(PostProcessShaderSource.passthroughSource, compiler: compiler)
        let bytes: [UInt8] = [0, 40, 128, 255]
        let input = makeInput(width: 4, height: 1, gray: bytes)
        let textures = try #require(PostProcessTextures(device: Self.device, width: 4, height: 1))
        let out = try runFrame(program, compiler: compiler, input: input, textures: textures)
        for (pixel, byte) in zip(out, bytes) {
            #expect(isClose(pixel, gray(byte)))
        }
    }

    @Test func redBrightnessBandTurnsOnlyMatchingPixelsRed() throws {
        let compiler = makeCompiler()
        let program = try program(PostProcessShaderSource.redBrightnessBandSource, compiler: compiler)
        // Brightness 0.020, 0.071, 0.502, 0.090: the 2nd and 4th are within 0.05...0.1.
        let bytes: [UInt8] = [5, 18, 128, 23]
        let input = makeInput(width: 4, height: 1, gray: bytes)
        let textures = try #require(PostProcessTextures(device: Self.device, width: 4, height: 1))
        let out = try runFrame(program, compiler: compiler, input: input, textures: textures)
        #expect(isClose(out[0], gray(5)))
        #expect(isClose(out[1], red))
        #expect(isClose(out[2], gray(128)))
        #expect(isClose(out[3], red))
    }

    @Test func redRowsExampleMarksWholeRowsAndLeavesTheRest() throws {
        let compiler = makeCompiler()
        let program = try program(PostProcessShaderSource.redRowsSource, compiler: compiler)
        // Row 0: too dark. Row 1: one pixel in range. Row 2: too bright.
        let bytes: [UInt8] = [5, 5, 5, 5,
                              128, 128, 18, 128,
                              200, 200, 200, 200]
        let input = makeInput(width: 4, height: 3, gray: bytes)
        let textures = try #require(PostProcessTextures(device: Self.device, width: 4, height: 3))
        let out = try runFrame(program, compiler: compiler, input: input, textures: textures)
        for x in 0..<4 {
            #expect(isClose(out[x], gray(5)))
            #expect(isClose(out[4 + x], red))
            #expect(isClose(out[8 + x], gray(200)))
        }

        // The canvas is cleared every frame: once the row no longer matches, it shows the input.
        let calm = makeInput(width: 4, height: 3, gray: [UInt8](repeating: 128, count: 12))
        let next = try runFrame(program, compiler: compiler, input: calm, textures: textures, prevIndex: 1)
        #expect(next.allSatisfy { isClose($0, gray(128)) })
    }

    @Test func redBlueRowsSplitsEachMatchingRowAtItsLeftmostMatch() throws {
        let compiler = makeCompiler()
        let program = try program(PostProcessShaderSource.redBlueRowsSource, compiler: compiler)
        // Row 0: no pixel in range. Row 1: in range at x = 1 and x = 3; the leftmost one splits it.
        let bytes: [UInt8] = [200, 200, 200, 200, 200,
                              128, 18, 128, 18, 128]
        let input = makeInput(width: 5, height: 2, gray: bytes)
        let textures = try #require(PostProcessTextures(device: Self.device, width: 5, height: 2))
        let out = try runFrame(program, compiler: compiler, input: input, textures: textures)
        let blue = SIMD4<Float>(0, 0, 1, 1)
        for x in 0..<5 {
            #expect(isClose(out[x], gray(200)))
        }
        #expect(isClose(out[5], red))
        #expect(isClose(out[6], gray(18)))
        #expect(isClose(out[7], blue))
        #expect(isClose(out[8], blue))
        #expect(isClose(out[9], blue))
    }

    @Test func examplesContainNoComments() {
        for example in PostProcessShaderSource.Example.allCases {
            #expect(!example.source.contains("//"), "\(example.rawValue)")
            #expect(!example.source.contains("/*"), "\(example.rawValue)")
        }
    }

    // MARK: Loop guard, feedback and inputs

    @Test func loopGuardEndsEndlessLoopsAtTheConfiguredLimit() throws {
        let source = """
        float4 postProcess(PostIn in, Src src, Canvas canvas, Prev prev) {
            int n = 0;
            while (true) { n++; }
            int m = 0;
            for (int i = 0; i < 100000000; i++) { m++; }
            return float4(float(n) / 1000.0, float(m) / 1000.0, 0, 1);
        }
        """
        let compiler = makeCompiler()
        let input = makeInput(width: 2, height: 2, gray: [0, 0, 0, 0])
        let textures = try #require(PostProcessTextures(device: Self.device, width: 2, height: 2))
        for limit in [100, 300] {
            let program = try program(source, loopLimit: limit, compiler: compiler)
            let out = try runFrame(program, compiler: compiler, input: input, textures: textures)
            let expected = Float(limit) / 1000
            #expect(abs(out[0].x - expected) < 0.001)
            #expect(abs(out[0].y - expected) < 0.001)
        }
    }

    @Test func prevHoldsThePreviousFrame() throws {
        let source = """
        float4 postProcess(PostIn in, Src src, Canvas canvas, Prev prev) {
            return prev.read(in.px) + float4(0.25, 0, 0, 0);
        }
        """
        let compiler = makeCompiler()
        let program = try program(source, compiler: compiler)
        let input = makeInput(width: 2, height: 2, gray: [0, 0, 0, 0])
        let textures = try #require(PostProcessTextures(device: Self.device, width: 2, height: 2))
        let first = try runFrame(program, compiler: compiler, input: input, textures: textures, prevIndex: 0)
        let second = try runFrame(program, compiler: compiler, input: input, textures: textures, prevIndex: 1)
        #expect(abs(first[0].x - 0.25) < 0.001)
        #expect(abs(second[0].x - 0.5) < 0.001)
    }

    @Test func timeAndScriptParamsReachTheShader() throws {
        let source = """
        float4 postProcess(PostIn in, Src src, Canvas canvas, Prev prev) {
            return float4(in.params[0], in.params[15], in.time, float(in.size.x));
        }
        """
        let manager = PostProcessShaderManager(device: Self.device)
        manager.setTime(2.5)
        manager.scriptParams.apply(from: [
            PostProcessScriptParams.key: StateValue(value: .floatArray([0.5] + Array(repeating: 0, count: 14) + [0.25]))
        ])
        let compiler = makeCompiler()
        let program = try program(source, compiler: compiler)
        let input = makeInput(width: 3, height: 1, gray: [0, 0, 0])
        let textures = try #require(PostProcessTextures(device: Self.device, width: 3, height: 1))
        let out = try runFrame(program, compiler: compiler, input: input, textures: textures,
                               uniforms: manager.makeUniforms(width: 3, height: 1, frame: 0))
        #expect(isClose(out[0], SIMD4<Float>(0.5, 0.25, 2.5, 3)))
    }

    @Test func shaderParamsParsing() {
        func parse(_ value: StateValue.Value?) -> [Float] {
            PostProcessScriptParams.parse(value.map { StateValue(value: $0) })
        }
        #expect(parse(nil) == [Float](repeating: 0, count: 16))
        #expect(parse(.float(0.5)).prefix(2) == [0.5, 0])
        // JS arrays of 3 or 4 numbers arrive as vectors.
        #expect(parse(.vector3(SIMD3(1, 2, 3))).prefix(4) == [1, 2, 3, 0])
        #expect(parse(.array([.float(1), .string("x"), .float(.nan), .float(4)])).prefix(4) == [1, 0, 0, 4])
        let long = parse(.floatArray((0..<20).map(Double.init)))
        #expect(long.count == 16)
        #expect(long.last == 15)

        let params = PostProcessScriptParams()
        params.apply(from: [PostProcessScriptParams.key: StateValue(value: .floatArray([1, 2]))])
        #expect(params.current().prefix(2) == [1, 2])
        params.apply(from: [:])   // the script stopped returning shaderParams
        #expect(params.current().allSatisfy { $0 == 0 })
    }

    // MARK: Manager

    /// Evaluates on the manager and waits for the result (done runs on main).
    @MainActor
    private func evaluate(_ manager: PostProcessShaderManager, _ source: String) async -> LiveCodeError? {
        await withCheckedContinuation { continuation in
            manager.evaluate(source, loopLimit: PostProcessShaderSource.defaultLoopLimit) { error in
                continuation.resume(returning: error)
            }
        }
    }

    @MainActor
    @Test func managerKeepsTheRunningShaderWhenANewVersionFailsAndBypassesItAfterAGPUFault() async throws {
        let manager = PostProcessShaderManager(device: Self.device)
        manager.captureTimeout = 0   // no render view in tests: use the generated test image
        manager.noteOutputSize(width: 64, height: 32)

        #expect(await evaluate(manager, PostProcessShaderSource.redBrightnessBandSource) == nil)
        let first = try #require(manager.activeProgram())
        #expect(manager.hasProgram)
        #expect(manager.statusText.contains("@ 64×32 (test image)"))

        let broken = await evaluate(manager, "float4 postProcess(PostIn in, Src src, Canvas canvas, Prev prev) { return nope; }")
        #expect(broken?.line == 1)
        #expect(manager.activeProgram() === first)

        // A GPU fault reported for an older program is ignored; for the running one it bypasses.
        manager.reportRuntimeFault(programID: first.id &+ 1000, message: "old")
        #expect(manager.activeProgram() === first)
        manager.reportRuntimeFault(programID: first.id, message: "GPU fault")
        #expect(manager.activeProgram() == nil)
        await Task.yield()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(manager.runtimeFault == "GPU fault")

        // The next good version runs again.
        #expect(await evaluate(manager, PostProcessShaderSource.passthroughSource) == nil)
        #expect(manager.activeProgram() != nil)
        #expect(manager.runtimeFault == nil)

        manager.unload()
        #expect(manager.activeProgram() == nil)
        #expect(!manager.hasProgram)
    }

    // MARK: Editor

    @MainActor
    @Test func shaderSessionAppliesOnSaveWithoutAFileAndUsesItsOwnScratchName() {
        let workspace = LiveCodeWorkspace()
        var evaluated: [String] = []
        workspace.shader.evaluator = { source, done in
            evaluated.append(source)
            done(nil)
        }
        #expect(workspace.shader.displayName == "scratch.metal")
        #expect(workspace.javascript.displayName == "scratch.js")
        #expect(workspace.shader.text == PostProcessShaderSource.passthroughSource)
        #expect(workspace.shader.evaluationMode == .onSave)

        LiveCodeActions.save(workspace.shader)
        #expect(evaluated == [PostProcessShaderSource.passthroughSource])

        workspace.loadShaderExample(.redRows)
        #expect(workspace.shader.text == PostProcessShaderSource.redRowsSource)
        #expect(evaluated.last == PostProcessShaderSource.redRowsSource)
    }

    @MainActor
    @Test func overlayStyleIsSharedBetweenTheEditors() {
        let workspace = LiveCodeWorkspace()
        workspace.javascript.style.fontSize = 31
        #expect(workspace.shader.style.fontSize == 31)
        workspace.shader.style.placement = .right
        #expect(workspace.javascript.style.placement == .right)
        #expect(workspace.javascript.overlayState === workspace.shader.overlayState)
    }

    @Test func metalHighlighterColorsTypesKeywordsAndComments() {
        let highlighter = LiveCodeSyntaxHighlighter(language: .metal)
        let storage = NSTextStorage(string: "float4 c = luma(x); if (c) return 0.5; // float4 in comment")
        highlighter.highlight(storage)
        let ns = storage.string as NSString
        func color(at text: String, offset: Int = 0) -> NSColor? {
            storage.attribute(.foregroundColor, at: ns.range(of: text).location + offset, effectiveRange: nil) as? NSColor
        }
        #expect(color(at: "float4") == highlighter.theme.type)
        #expect(color(at: "luma") == highlighter.theme.global)
        #expect(color(at: "return") == highlighter.theme.keyword)
        #expect(color(at: "0.5") == highlighter.theme.number)
        #expect(color(at: "// float4", offset: 3) == highlighter.theme.comment)
    }
}
