//
//  LineSegmentShaderTests.swift
//  HyperobjectsMacOSTests
//
//  The line transform kernels of Shaders.metal, run headless: what a segment carries to the
//  screen-space pass after clipping and tessellation.
//

import Testing
import Foundation
import Metal
import simd
@testable import HyperobjectsMacOS

/// Runs one transform kernel on the app's shader library and returns the screen-space
/// segments it emitted. The tests are hosted in the app, so the default library is the app's.
struct LineTransformHarness {
    static let device = MTLCreateSystemDefaultDevice()!
    static let library = device.makeDefaultLibrary()!

    static let viewSize = 256
    static let capacity = 256
    static let antiAliasPx: Float = 0.808

    static func uniforms() -> Uniforms {
        var u = Uniforms()
        u.viewWidth = Int32(viewSize)
        u.viewHeight = Int32(viewSize)
        u.antiAliasPx = antiAliasPx
        u.lineColorStrength = 1
        u.lineCapacity = UInt32(capacity)
        return u
    }

    /// Clip-space stroke radius the kernels expand the frustum by, for a widest half width.
    static func radNdc(maxHalfWidth: Float) -> Float {
        (maxHalfWidth + antiAliasPx) * 2 / Float(viewSize)
    }

    static func run<Segment>(kernel: String, segments: [Segment], mvp: float4x4,
                             view: float4x4 = matrix_identity_float4x4) throws -> [LinearSegScreenSpace] {
        try render(kernel: kernel, segments: segments, mvp: mvp, view: view, draw: false).segments
    }

    /// Transforms the segments and, with `draw`, runs drawLines over a black viewSize² frame.
    /// `pixels` is row-major, top row first.
    static func render<Segment>(kernel: String, segments: [Segment], mvp: float4x4,
                                view: float4x4 = matrix_identity_float4x4,
                                draw: Bool = true) throws -> (segments: [LinearSegScreenSpace], pixels: [SIMD4<Float>]) {
        let device = Self.device
        let function = try #require(library.makeFunction(name: kernel))
        let pipeline = try device.makeComputePipelineState(function: function)

        let bins = ((viewSize + Int(BIN_SIZE) - 1) / Int(BIN_SIZE)) * ((viewSize + Int(BIN_SIZE) - 1) / Int(BIN_SIZE))
        var mvp = mvp
        var view = view
        var uniforms = uniforms()
        var count = UInt32(segments.count)

        let segmentBuffer = try #require(segments.withUnsafeBytes {
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        })
        let outBuffer = try #require(device.makeBuffer(length: MemoryLayout<LinearSegScreenSpace>.stride * capacity, options: .storageModeShared))
        let binCounts = try #require(device.makeBuffer(length: MemoryLayout<UInt32>.stride * bins, options: .storageModeShared))
        memset(binCounts.contents(), 0, binCounts.length)
        let offsets = (0..<bins).map { UInt32($0 * capacity) }
        let binOffsets = try #require(device.makeBuffer(bytes: offsets, length: MemoryLayout<UInt32>.stride * bins, options: .storageModeShared))
        let binList = try #require(device.makeBuffer(length: MemoryLayout<UInt32>.stride * bins * capacity, options: .storageModeShared))
        var alloc = SegAlloc(next: 0, capacity: UInt32(capacity))
        let allocBuffer = try #require(device.makeBuffer(bytes: &alloc, length: MemoryLayout<SegAlloc>.stride, options: .storageModeShared))
        let random = [SIMD4<Float>](repeating: SIMD4<Float>(repeating: 0.5), count: 1000)
        let randomBuffer = try #require(device.makeBuffer(bytes: random, length: MemoryLayout<SIMD4<Float>>.stride * random.count, options: .storageModeShared))

        let queue = try #require(device.makeCommandQueue())
        let commandBuffer = try #require(queue.makeCommandBuffer())
        let encoder = try #require(commandBuffer.makeComputeCommandEncoder())
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(segmentBuffer, offset: 0, index: 0)
        encoder.setBytes(&mvp, length: MemoryLayout<float4x4>.stride, index: 1)
        encoder.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 2)
        encoder.setBuffer(outBuffer, offset: 0, index: 3)
        encoder.setBuffer(binCounts, offset: 0, index: 4)
        encoder.setBuffer(binOffsets, offset: 0, index: 5)
        encoder.setBuffer(binList, offset: 0, index: 6)
        encoder.setBytes(&count, length: MemoryLayout<UInt32>.stride, index: 7)
        encoder.setBuffer(allocBuffer, offset: 0, index: 8)
        encoder.setBuffer(randomBuffer, offset: 0, index: 9)
        encoder.setBytes(&view, length: MemoryLayout<float4x4>.stride, index: 10)
        encoder.dispatchThreads(MTLSize(width: segments.count, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        encoder.endEncoding()

        var outTexture: MTLTexture?
        if draw {
            func texture(_ size: Int, _ usage: MTLTextureUsage) throws -> MTLTexture {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: size, height: size, mipmapped: false)
                descriptor.usage = usage
                descriptor.storageMode = .shared
                return try #require(device.makeTexture(descriptor: descriptor))
            }
            let out = try texture(viewSize, [.shaderWrite, .shaderRead])
            let previous = try texture(viewSize, .shaderRead)
            previous.replace(region: MTLRegionMake2D(0, 0, viewSize, viewSize), mipmapLevel: 0,
                             withBytes: [UInt16](repeating: 0, count: viewSize * viewSize * 4), bytesPerRow: viewSize * 8)
            let bandField = try texture(1, .shaderRead)
            var bandUniforms = BandFieldUniforms()

            let drawPipeline = try device.makeComputePipelineState(function: try #require(library.makeFunction(name: "drawLines")))
            let drawEncoder = try #require(commandBuffer.makeComputeCommandEncoder())
            drawEncoder.setComputePipelineState(drawPipeline)
            drawEncoder.setTexture(out, index: 0)
            drawEncoder.setTexture(bandField, index: 1)
            drawEncoder.setTexture(previous, index: 2)
            drawEncoder.setBuffer(outBuffer, offset: 0, index: 0)
            drawEncoder.setBuffer(binCounts, offset: 0, index: 1)
            drawEncoder.setBuffer(binOffsets, offset: 0, index: 2)
            drawEncoder.setBuffer(binList, offset: 0, index: 3)
            drawEncoder.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 4)
            drawEncoder.setBuffer(randomBuffer, offset: 0, index: 5)
            drawEncoder.setBytes(&bandUniforms, length: MemoryLayout<BandFieldUniforms>.stride, index: 6)
            // 16 divides the bin size, so a threadgroup never spans two bins.
            drawEncoder.dispatchThreads(MTLSize(width: viewSize, height: viewSize, depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            drawEncoder.endEncoding()
            outTexture = out
        }

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        #expect(commandBuffer.status == .completed)

        let emitted = min(Int(allocBuffer.contents().load(as: SegAlloc.self).next), capacity)
        let out = outBuffer.contents().bindMemory(to: LinearSegScreenSpace.self, capacity: capacity)
        let segs = (0..<emitted).map { out[$0] }

        var pixels: [SIMD4<Float>] = []
        if let outTexture {
            var halves = [UInt16](repeating: 0, count: viewSize * viewSize * 4)
            outTexture.getBytes(&halves, bytesPerRow: viewSize * 8, from: MTLRegionMake2D(0, 0, viewSize, viewSize), mipmapLevel: 0)
            pixels = stride(from: 0, to: halves.count, by: 4).map {
                SIMD4<Float>(float(fromHalf: halves[$0]), float(fromHalf: halves[$0 + 1]),
                             float(fromHalf: halves[$0 + 2]), float(fromHalf: halves[$0 + 3]))
            }
        }
        return (segs, pixels)
    }

    /// IEEE half to Float (normal numbers and zero; the test images hold nothing else).
    static func float(fromHalf h: UInt16) -> Float {
        let sign: Float = (h & 0x8000) != 0 ? -1 : 1
        let exponent = Int((h >> 10) & 0x1F)
        let mantissa = Float(h & 0x3FF)
        if exponent == 0 { return sign * mantissa / 1024 * pow(2, -14) }
        return sign * (1 + mantissa / 1024) * pow(2, Float(exponent - 15))
    }
}

func isClose(_ a: Float, _ b: Float, tolerance: Float = 1e-3) -> Bool { abs(a - b) <= tolerance }
func isClose(_ a: SIMD4<Float>, _ b: SIMD4<Float>, tolerance: Float = 1e-3) -> Bool {
    simd_reduce_max(simd_abs(a - b)) <= tolerance
}

struct LineSegmentShaderTests {
    let red = SIMD4<Float>(1, 0, 0, 1)
    let blue = SIMD4<Float>(0, 0, 1, 1)

    /// Camera at z = 5 looking at the origin, as in MetalRenderer: view depth = 5 - z.
    let camera = matrix_lookAt_rh(eye: [0, 0, 5], target: [0, 0, 0], up: [0, 1, 0])

    func cameraDistance(farDistance: Float) -> LineColorParams {
        LineDistanceColoring(nearColor: red, farColor: blue, farDistance: farDistance, steepness: 6, offset: 0.5).shaderParams
    }

    /// What drawLines computes for pixel centre `p` on `seg`: the perspective-correct distance
    /// (u) and how much it changes over one pixel along the segment.
    func distanceAtPixel(_ seg: LinearSegScreenSpace, _ p: SIMD2<Float>) -> (u: Float, uPerPixel: Float) {
        let b = seg.p1_ss - seg.p0_ss
        let l2 = max(simd_length_squared(b), 1e-9)
        let t = min(max(simd_dot(p - seg.p0_ss, b) / l2, 0), 1)
        let iw0 = 1 / seg.w0_clip, iw1 = 1 / seg.w1_clip
        let a0 = seg.distance0 * iw0, a1 = seg.distance1 * iw1
        let a = a0 + (a1 - a0) * t, iw = iw0 + (iw1 - iw0) * t
        let dudt = ((a1 - a0) * iw - a * (iw1 - iw0)) / (iw * iw)
        return (a / iw, abs(dudt) / sqrt(l2))
    }

    /// The renderer's perspective camera (z = 5, 60° field of view) for the square test view.
    var perspectiveMVP: float4x4 {
        let projection = matrix_perspective_metal_rh(fovY: .pi / 3, aspect: 1, nearZ: 0.1, farZ: 100)
        let flipY = float4x4(diagonal: SIMD4<Float>(1, -1, 1, 1))
        return flipY * projection * camera
    }

    // MARK: Camera-distance colouring

    @Test func distanceModeCarriesTheViewDepthOfClippedEndsAndUnblendedColours() throws {
        // Identity MVP keeps clip space simple; only the view matrix sets the depth (5 ... 13).
        // The line leaves the right edge, so its end is clipped at tEdge.
        var s = linear(from: [0, 0, 0], to: [4, 0, -8])
        s.colorStartCenter = red
        s.colorEndCenter = blue
        s.colorParams = cameraDistance(farDistance: 10)
        let seg = try #require(LineTransformHarness.run(kernel: "transformAndBinLinear", segments: [s],
                                                        mvp: matrix_identity_float4x4, view: camera).first)
        let tEdge = (1 + LineTransformHarness.radNdc(maxHalfWidth: 10)) / 4

        #expect(isClose(seg.distance0, 0.5))
        #expect(isClose(seg.distance1, (5 + 8 * tEdge) / 10))
        #expect(isClose(seg.colorStartCenter, red), "near colour is not blended by the clip")
        #expect(isClose(seg.colorEndCenter, blue), "far colour is not blended by the clip")
        #expect(seg.colorParams.mode == LINE_COLOR_MODE_CAMERA_DISTANCE)
        #expect(isClose(seg.colorParams.farDistance, 10))
        #expect(isClose(seg.colorParams.steepness, 6))
        #expect(isClose(seg.colorParams.offset, 0.5))
    }

    @Test func curvePiecesCarryTheViewDepthOfTheirEnds() throws {
        // An on-screen quadratic with control-point depths 5, 12 and 15.
        var curve = QuadraticSeg3D()
        curve.pathID = 3
        curve.p0_world = SIMD4<Float>(-0.5, -0.5, 0, 1)
        curve.p1_world = SIMD4<Float>(0, 0.5, -7, 1)
        curve.p2_world = SIMD4<Float>(0.5, -0.5, -10, 1)
        curve.halfWidthStartPx = 2
        curve.halfWidthEndPx = 2
        curve.noiseFloor = 1
        curve.colorStartCenter = red
        curve.colorEndCenter = blue
        curve.colorParams = cameraDistance(farDistance: 20)

        let segs = try LineTransformHarness.run(kernel: "transformAndBinQuadratic", segments: [curve],
                                                mvp: matrix_identity_float4x4, view: camera)
        let pieceCount = Int(try #require(segs.first).totalSegs)
        #expect(segs.count == pieceCount)

        func depth(_ t: Float) -> Float { ((1 - t) * (1 - t) * 5 + 2 * (1 - t) * t * 12 + t * t * 15) / 20 }
        var t: Float = 0
        var bounds: [(Float, Float)] = []
        for _ in 0..<pieceCount {
            let tn = min(1, t + 1 / Float(pieceCount))
            bounds.append((t, tn))
            t = tn
        }
        for seg in segs {
            let (t0, t1) = bounds[Int(seg.segIndex)]
            #expect(isClose(seg.distance0, depth(t0)), "piece \(seg.segIndex) start depth")
            #expect(isClose(seg.distance1, depth(t1)), "piece \(seg.segIndex) end depth")
            #expect(isClose(seg.colorStartCenter, red) && isClose(seg.colorEndCenter, blue))
        }
    }

    @Test func distanceModeColoursEachPixelByItsPerspectiveCorrectDepth() throws {
        // A line receding from depth 3 to depth 20 under the renderer's perspective camera.
        var s = linear(from: [-0.6, -0.3, 2], to: [0.6, 0.3, -15], widths: (4, 4))
        s.colorParams = LineDistanceColoring(nearColor: red, farColor: blue, farDistance: 20, steepness: 6, offset: 0.5).shaderParams

        let (segs, pixels) = try LineTransformHarness.render(kernel: "transformAndBinLinear", segments: [s],
                                                             mvp: perspectiveMVP, view: camera)
        let seg = try #require(segs.first)
        #expect(isClose(seg.distance0, 3.0 / 20))
        #expect(isClose(seg.distance1, 1))

        let size = LineTransformHarness.viewSize
        let b = seg.p1_ss - seg.p0_ss
        var maxScreenLinearDifference: Float = 0
        for f in stride(from: Float(0.1), through: 0.9, by: 0.1) {
            let onLine = seg.p0_ss + f * b
            let (px, py) = (Int(onLine.x), Int(onLine.y))
            let p = SIMD2<Float>(Float(px) + 0.5, Float(py) + 0.5)
            let tLine = min(max(simd_dot(p - seg.p0_ss, b) / simd_length_squared(b), 0), 1)
            // Perspective-correct depth at the pixel centre.
            let (u, uPerPixel) = distanceAtPixel(seg, p)
            let blend = cameraDistanceSigmoid(u, steepness: 6, offset: 0.5, uPerPixel: uPerPixel)
            let expected = simd_mix(red, blue, SIMD4<Float>(repeating: blend))

            let pixel = pixels[py * size + px]
            #expect(isClose(pixel, expected, tolerance: 4e-3), "pixel (\(px), \(py)): \(pixel) vs \(expected)")

            let uScreenLinear = seg.distance0 + (seg.distance1 - seg.distance0) * tLine
            maxScreenLinearDifference = max(maxScreenLinearDifference,
                                            abs(cameraDistanceSigmoid(uScreenLinear, steepness: 6, offset: 0.5) - blend))
        }
        // Guards the test itself: depth interpolated linearly on screen would look clearly different.
        #expect(maxScreenLinearDifference > 0.1)
    }

    @Test func veryHighSteepnessGivesAnAntiAliasedEdgeAboutOnePixelWide() throws {
        // The receding line again, with the edge at depth 10 (offset 0.5 of far distance 20)
        // and a steepness far beyond what one pixel can show.
        var s = linear(from: [-0.6, -0.3, 2], to: [0.6, 0.3, -15], widths: (4, 4))
        s.colorParams = LineDistanceColoring(nearColor: red, farColor: blue, farDistance: 20, steepness: 1e6, offset: 0.5).shaderParams

        let (segs, pixels) = try LineTransformHarness.render(kernel: "transformAndBinLinear", segments: [s],
                                                             mvp: perspectiveMVP, view: camera)
        let seg = try #require(segs.first)
        let size = LineTransformHarness.viewSize
        let b = seg.p1_ss - seg.p0_ss
        let length = simd_length(b)

        // Every pixel the centre line passes through, in order along the line.
        var visited = Set<Int>()
        var edgePositions: [Float] = []   // position along the line (px) of pixels mid-transition
        var blends: [Float] = []
        for step in 0...Int(length * 4) {
            let onLine = seg.p0_ss + (Float(step) / (length * 4)) * b
            let (px, py) = (Int(onLine.x), Int(onLine.y))
            guard visited.insert(py * size + px).inserted else { continue }
            let p = SIMD2<Float>(Float(px) + 0.5, Float(py) + 0.5)
            let (u, uPerPixel) = distanceAtPixel(seg, p)
            let expected = cameraDistanceSigmoid(u, steepness: 1e6, offset: 0.5, uPerPixel: uPerPixel)

            let pixel = pixels[py * size + px]
            let blend = pixel.z   // red -> blue: the blue channel is the blend factor
            #expect(isClose(pixel, simd_mix(red, blue, SIMD4<Float>(repeating: expected)), tolerance: 6e-3),
                    "pixel (\(px), \(py)): \(pixel), expected blend \(expected)")
            blends.append(blend)
            if blend > 0.05 && blend < 0.95 {
                edgePositions.append(simd_dot(p - seg.p0_ss, b) / length)
            }
        }

        #expect(blends.first.map { $0 < 0.01 } == true, "near end is the near colour")
        #expect(blends.last.map { $0 > 0.99 } == true, "far end is the far colour")
        // Anti-aliased (at least one in-between pixel), and sharp: 5%...95% spans ~1.5 px.
        #expect(!edgePositions.isEmpty)
        #expect((edgePositions.max() ?? 0) - (edgePositions.min() ?? 0) <= 2)
    }

    // MARK: Clipping

    /// A straight segment in clip space (identity MVP, so world = clip with w = 1).
    func linear(from p0: SIMD3<Float>, to p1: SIMD3<Float>, widths: (Float, Float) = (2, 10)) -> LinearSeg3D {
        var s = LinearSeg3D()
        s.pathID = 1
        s.p0_world = SIMD4<Float>(p0, 1)
        s.p1_world = SIMD4<Float>(p1, 1)
        s.halfWidthStartPx = widths.0
        s.halfWidthEndPx = widths.1
        s.noiseFloor = 1
        s.colorStartCenter = red
        s.colorEndCenter = blue
        return s
    }

    @Test func clippedLineKeepsTheColourAndWidthOfTheVisiblePart() throws {
        // Runs from the centre to x = 4, far past the right edge (x = 1 + stroke radius).
        let segs = try LineTransformHarness.run(kernel: "transformAndBinLinear",
                                                segments: [linear(from: [0, 0, 0.5], to: [4, 0, 0.5])],
                                                mvp: matrix_identity_float4x4)
        let seg = try #require(segs.first)
        let tEdge = (1 + LineTransformHarness.radNdc(maxHalfWidth: 10)) / 4

        #expect(isClose(seg.colorStartCenter, red))
        #expect(isClose(seg.colorEndCenter, simd_mix(red, blue, SIMD4<Float>(repeating: tEdge))))
        #expect(isClose(seg.halfWidthStartPx, 2))
        #expect(isClose(seg.halfWidthEndPx, 2 + 8 * tEdge))
    }

    @Test func lineCrossingTheNearPlaneKeepsTheColourOfTheVisiblePart() throws {
        // w = world z: the line runs from w = 2 to w = -2, through the near plane at w ≈ 0.
        // Its visible part ends where it leaves the right edge: x = w * (1 + radius), x = 0.5.
        let mvp = float4x4(SIMD4<Float>(1, 0, 0, 0),
                           SIMD4<Float>(0, 1, 0, 0),
                           SIMD4<Float>(0, 0, 0, 1),
                           SIMD4<Float>(0, 0, 0, 0))
        let segs = try LineTransformHarness.run(kernel: "transformAndBinLinear",
                                                segments: [linear(from: [0.5, 0, 2], to: [0.5, 0, -2])],
                                                mvp: mvp)
        let seg = try #require(segs.first)
        let wEdge = 0.5 / (1 + LineTransformHarness.radNdc(maxHalfWidth: 10))
        let tEdge = (2 - wEdge) / 4

        #expect(isClose(seg.colorStartCenter, red))
        #expect(isClose(seg.colorEndCenter, simd_mix(red, blue, SIMD4<Float>(repeating: tEdge))))
        #expect(isClose(seg.halfWidthEndPx, 2 + 8 * tEdge))
    }

    @Test func curvePiecesKeepTheColourAndWidthOfTheirEndsWhenClippedOrTurned() throws {
        // A quadratic in a straight line, entering from the left edge: x(t) = -3 + 4t - 0.5t²
        // (increasing). The kernel cuts it into pieces, clips the one crossing the expanded left
        // edge, and turns a piece that runs from off-screen to on-screen around so it starts
        // at its on-screen end. Every end must keep the colour and width of its own point.
        var curve = QuadraticSeg3D()
        curve.pathID = 2
        curve.p0_world = SIMD4<Float>(-3, 0, 0.5, 1)
        curve.p1_world = SIMD4<Float>(-1, 0, 0.5, 1)
        curve.p2_world = SIMD4<Float>(0.5, 0, 0.5, 1)
        curve.halfWidthStartPx = 2
        curve.halfWidthEndPx = 10
        curve.noiseFloor = 1
        curve.colorStartCenter = red
        curve.colorEndCenter = blue

        let segs = try LineTransformHarness.run(kernel: "transformAndBinQuadratic", segments: [curve], mvp: matrix_identity_float4x4)
        let pieceCount = Int(try #require(segs.first).totalSegs)

        func x(_ t: Float) -> Float { -3 + 4 * t - 0.5 * t * t }
        func color(_ t: Float) -> SIMD4<Float> { simd_mix(red, blue, SIMD4<Float>(repeating: t)) }
        func width(_ t: Float) -> Float { 2 + 8 * t }
        let xEdge = -(1 + LineTransformHarness.radNdc(maxHalfWidth: 10))

        // Piece bounds as the kernel accumulates them.
        var bounds: [(Float, Float)] = []
        var t: Float = 0
        let dt = 1 / Float(pieceCount)
        for _ in 0..<pieceCount {
            let tn = min(1, t + dt)
            bounds.append((t, tn))
            t = tn
        }

        #expect(segs.contains { $0.p0_ss.x > $0.p1_ss.x }, "a piece entering the screen is turned around")
        #expect(segs.contains { x(bounds[Int($0.segIndex)].0) < xEdge }, "a piece is clipped at the left edge")

        for seg in segs {
            let (t0, t1) = bounds[Int(seg.segIndex)]
            // The left end moves to the edge when the piece is clipped there (linear in clip space).
            let low = x(t0) < xEdge ? t0 + (t1 - t0) * (xEdge - x(t0)) / (x(t1) - x(t0)) : t0
            let turned = seg.p0_ss.x > seg.p1_ss.x
            let (startT, endT) = turned ? (t1, low) : (low, t1)

            #expect(isClose(seg.colorStartCenter, color(startT)), "piece \(seg.segIndex) start colour")
            #expect(isClose(seg.colorEndCenter, color(endT)), "piece \(seg.segIndex) end colour")
            #expect(isClose(seg.halfWidthStartPx, width(startT), tolerance: 5e-3), "piece \(seg.segIndex) start width")
            #expect(isClose(seg.halfWidthEndPx, width(endT), tolerance: 5e-3), "piece \(seg.segIndex) end width")
        }
    }
}
