//
//  LineCapTests.swift
//  HyperobjectsMacOSTests
//
//  Line caps: round or flat, per end. A flat end is cut square to the line exactly at its end
//  point on screen, for straight lines and for curves (whose pieces all share the cut). Also
//  what a Line hands the shader, and how the Cube scene and live-coding scripts set the caps.
//

import Testing
import Foundation
import JavaScriptCore
import Metal
import SwiftUI
import simd
@testable import HyperobjectsMacOS

/// Metal's smoothstep (also with edge0 > edge1, as the line shader uses it).
private func smoothstep(_ e0: Float, _ e1: Float, _ x: Float) -> Float {
    let t = min(max((x - e0) / (e1 - e0), 0), 1)
    return t * t * (3 - 2 * t)
}

struct LineCapShaderTests {
    let white = SIMD4<Float>(1, 1, 1, 1)
    let size = LineTransformHarness.viewSize
    let aa = LineTransformHarness.antiAliasPx

    /// Clip-space point (identity MVP, w = 1) at screen position (x, y) px of the test view.
    func clip(_ s: SIMD2<Float>) -> SIMD4<Float> {
        let scale: Float = 2 / Float(size)
        let ndc: SIMD2<Float> = s * scale - SIMD2<Float>(repeating: 1)
        return SIMD4<Float>(ndc.x, ndc.y, 0.5, 1)
    }

    func whiteLine(_ a: SIMD2<Float>, _ b: SIMD2<Float>, halfWidths: (Float, Float) = (6, 6), caps: UInt32) -> LinearSeg3D {
        var s = LinearSeg3D()
        s.pathID = 1
        s.p0_world = clip(a)
        s.p1_world = clip(b)
        s.halfWidthStartPx = halfWidths.0
        s.halfWidthEndPx = halfWidths.1
        s.noiseFloor = 1
        s.colorStartCenter = white
        s.colorEndCenter = white
        s.capFlags = caps
        return s
    }

    /// Coverage of pixel (x, y): a white line on black, so the red channel.
    func coverage(_ pixels: [SIMD4<Float>], _ x: Int, _ y: Int) -> Float { pixels[y * size + x].x }

    func renderLinear(_ s: LinearSeg3D) throws -> (segments: [LinearSegScreenSpace], pixels: [SIMD4<Float>]) {
        try LineTransformHarness.render(kernel: "transformAndBinLinear", segments: [s], mvp: matrix_identity_float4x4)
    }

    // MARK: Straight lines

    @Test func flatEndsSitExactlyOnTheEndPoints() throws {
        // Horizontal, both ends on pixel centres: (64.5, 128.5) -> (192.5, 128.5), half width 6.
        let line = whiteLine([64.5, 128.5], [192.5, 128.5], caps: LINE_CAP_FLAT_START | LINE_CAP_FLAT_END)
        let (_, pixels) = try renderLinear(line)

        // Across the line (well within the width), the edge is the same: square to the line.
        for y in 124...132 {
            #expect(isClose(coverage(pixels, 64, y), 0.5, tolerance: 0.01), "start, row \(y)")
            #expect(isClose(coverage(pixels, 192, y), 0.5, tolerance: 0.01), "end, row \(y)")
            #expect(coverage(pixels, 65, y) > 0.99 && coverage(pixels, 191, y) > 0.99, "one pixel inside, row \(y)")
            #expect(coverage(pixels, 63, y) == 0 && coverage(pixels, 193, y) == 0, "one pixel beyond, row \(y)")
        }
        // Nothing of a round cap is left beyond either end.
        for x in 56...62 { #expect(coverage(pixels, x, 128) == 0, "beyond the start, x \(x)") }
        for x in 194...200 { #expect(coverage(pixels, x, 128) == 0, "beyond the end, x \(x)") }
    }

    @Test func roundEndsStillReachPastTheEndPoints() throws {
        let line = whiteLine([64.5, 128.5], [192.5, 128.5], caps: 0)
        let (_, pixels) = try renderLinear(line)
        #expect(coverage(pixels, 60, 128) > 0.99)
        #expect(coverage(pixels, 196, 128) > 0.99)
    }

    @Test func eachEndHasItsOwnCap() throws {
        // Flat end, round start; a diagonal, tapered line (half width 3 -> 9).
        let a = SIMD2<Float>(50.5, 60.5), b = SIMD2<Float>(180.5, 170.5)
        let line = whiteLine(a, b, halfWidths: (3, 9), caps: LINE_CAP_FLAT_END)
        let (segs, pixels) = try renderLinear(line)
        let seg = try #require(segs.first)
        let dir = simd_normalize(b - a)
        #expect(seg.flatEndRadius.x == 0, "round start: nothing cut")
        #expect(isClose(seg.flatEndRadius.y, 9 + aa))
        #expect(simd_distance(SIMD2<Float>(seg.flatEnd.x, seg.flatEnd.y), b) < 1e-3)
        #expect(simd_distance(SIMD2<Float>(seg.flatEnd.z, seg.flatEnd.w), dir) < 1e-5)

        // Round start: covered a little before it, along the line.
        let beforeStart = a - dir * 2
        #expect(coverage(pixels, Int(beforeStart.x), Int(beforeStart.y)) > 0.5)

        // Every pixel around the flat end matches the shader's coverage: the side edges at the
        // half width (at the closest point) times the end edge, square to the line through b.
        let ab = b - a
        var checkedBeyond = 0, checkedInside = 0
        for y in 150..<200 {
            for x in 160..<210 {
                let p = SIMD2<Float>(Float(x) + 0.5, Float(y) + 0.5)
                let t = min(max(simd_dot(p - a, ab) / simd_length_squared(ab), 0), 1)
                let halfWidth = 3 + 6 * t
                let side = smoothstep(halfWidth + aa, halfWidth - aa, simd_distance(p, a + t * ab))
                let along = simd_dot(p - b, dir)
                let end = simd_distance(p, b) <= 9 + aa ? smoothstep(aa, -aa, along) : 1
                let expected = side * end
                #expect(isClose(coverage(pixels, x, y), expected, tolerance: 4e-3),
                        "pixel (\(x), \(y)): \(coverage(pixels, x, y)) vs \(expected)")
                if along > aa && side > 0 { checkedBeyond += 1 }
                if along < -aa && side > 0.99 { checkedInside += 1 }
            }
        }
        // Guards the test itself: it saw pixels a round end would cover, and the full width.
        #expect(checkedBeyond > 20 && checkedInside > 100)
    }

    @Test func aFlatEndJustOutsideTheViewKeepsItsPlace() throws {
        // Ends 3 px past the right edge (inside the margin the kernel keeps for the stroke).
        let nearEdge = whiteLine([100.5, 128.5], [259, 128.5], caps: LINE_CAP_FLAT_END)
        let (segs, pixels) = try renderLinear(nearEdge)
        let seg = try #require(segs.first)
        #expect(isClose(seg.flatEnd.x, 259, tolerance: 1e-3), "not pulled onto the edge")
        #expect(seg.flatEndRadius.y > 0)
        #expect(coverage(pixels, 255, 128) > 0.99, "the last column is not cut")

        // Far outside: its cut region is off screen, nothing to cut.
        let farOutside = whiteLine([100.5, 128.5], [600, 128.5], caps: LINE_CAP_FLAT_END)
        let (farSegs, farPixels) = try renderLinear(farOutside)
        #expect(try #require(farSegs.first).flatEndRadius.y == 0)
        #expect(coverage(farPixels, 255, 128) > 0.99)
    }

    // MARK: Perspective

    /// The renderer's perspective camera (z = 5, 60° field of view) for the square test view.
    var perspectiveMVP: float4x4 {
        let camera = matrix_lookAt_rh(eye: [0, 0, 5], target: [0, 0, 0], up: [0, 1, 0])
        let projection = matrix_perspective_metal_rh(fovY: .pi / 3, aspect: 1, nearZ: 0.1, farZ: 100)
        return float4x4(diagonal: SIMD4<Float>(1, -1, 1, 1)) * projection * camera
    }

    func worldLine(_ a: SIMD3<Float>, _ b: SIMD3<Float>, caps: UInt32) -> LinearSeg3D {
        var s = whiteLine([0, 0], [0, 0], caps: caps)
        s.p0_world = SIMD4<Float>(a, 1)
        s.p1_world = SIMD4<Float>(b, 1)
        return s
    }

    @Test func flatEndsAreSquareToTheLineOnScreenInPerspective() throws {
        // A line receding from depth 3 to depth 20; both ends on screen.
        let s = worldLine([-0.6, -0.3, 2], [0.6, 0.3, -15], caps: LINE_CAP_FLAT_START | LINE_CAP_FLAT_END)
        let segs = try LineTransformHarness.run(kernel: "transformAndBinLinear", segments: [s], mvp: perspectiveMVP)
        let seg = try #require(segs.first)
        let onScreen = simd_normalize(seg.p1_ss - seg.p0_ss)
        #expect(simd_distance(SIMD2<Float>(seg.flatEnd.z, seg.flatEnd.w), onScreen) < 1e-4)
        #expect(simd_distance(SIMD2<Float>(seg.flatStart.z, seg.flatStart.w), -onScreen) < 1e-4)
        #expect(simd_distance(SIMD2<Float>(seg.flatEnd.x, seg.flatEnd.y), seg.p1_ss) < 1e-2)
        #expect(simd_distance(SIMD2<Float>(seg.flatStart.x, seg.flatStart.y), seg.p0_ss) < 1e-2)
    }

    @Test func aFlatEndedLineSeenEndOnDrawsNothing() throws {
        // Along the view axis: a single point on screen. Round ends draw a dot.
        let flat = worldLine([0, 0, 1], [0, 0, -1], caps: LINE_CAP_FLAT_END)
        let round = worldLine([0, 0, 1], [0, 0, -1], caps: 0)
        #expect(try LineTransformHarness.run(kernel: "transformAndBinLinear", segments: [flat], mvp: perspectiveMVP).isEmpty)
        #expect(!(try LineTransformHarness.run(kernel: "transformAndBinLinear", segments: [round], mvp: perspectiveMVP).isEmpty))
    }

    // MARK: Curves

    /// Checks a thick curve's flat ends against the same curve with round ends: nothing past
    /// either end (within the cut radius, beyond the anti-aliasing), every other pixel exactly
    /// as with round ends, and one shared cut for all pieces. (Compared with the round render
    /// rather than full coverage: thick curves have partly covered pixels inside their body,
    /// with round ends too, because pieces of one path merge per pixel and the first wins.)
    func expectFlatCurveEnds<Curve>(kernel: String, curve make: (UInt32) -> Curve, start: SIMD2<Float>, end: SIMD2<Float>,
                                    startOut: SIMD2<Float>, endOut: SIMD2<Float>, halfWidth: Float) throws {
        let (segs, pixels) = try LineTransformHarness.render(kernel: kernel, segments: [make(LINE_CAP_FLAT_START | LINE_CAP_FLAT_END)],
                                                             mvp: matrix_identity_float4x4)
        let (_, roundPixels) = try LineTransformHarness.render(kernel: kernel, segments: [make(0)], mvp: matrix_identity_float4x4)
        try #require(segs.count > 4, "the curve is cut into pieces")
        // The same cut for every piece, at the curve's ends and square to its tangents there.
        for seg in segs {
            #expect(seg.flatStart == segs[0].flatStart && seg.flatEnd == segs[0].flatEnd && seg.flatEndRadius == segs[0].flatEndRadius)
        }
        let first = segs[0]
        #expect(simd_distance(SIMD2<Float>(first.flatStart.x, first.flatStart.y), start) < 1e-3)
        #expect(simd_distance(SIMD2<Float>(first.flatEnd.x, first.flatEnd.y), end) < 1e-3)
        #expect(simd_distance(SIMD2<Float>(first.flatStart.z, first.flatStart.w), startOut) < 1e-4)
        #expect(simd_distance(SIMD2<Float>(first.flatEnd.z, first.flatEnd.w), endOut) < 1e-4)

        let radius = halfWidth + aa
        var coveredByRoundEnds = 0
        for y in 0..<size {
            for x in 0..<size {
                let p = SIMD2<Float>(Float(x) + 0.5, Float(y) + 0.5)
                var past = false, inAntiAliasing = false
                for (point, out) in [(start, startOut), (end, endOut)] where simd_distance(p, point) <= radius {
                    let along = simd_dot(p - point, out)
                    if along > aa + 0.01 { past = true } else if along >= -aa - 0.01 { inAntiAliasing = true }
                }
                if past {
                    // The joints of the pieces before the end are round and reach past it when
                    // pieces are shorter than the half width: they are cut too.
                    #expect(coverage(pixels, x, y) == 0, "pixel (\(x), \(y)) is past an end")
                    if coverage(roundPixels, x, y) > 0.5 { coveredByRoundEnds += 1 }
                } else if !inAntiAliasing {
                    #expect(coverage(pixels, x, y) == coverage(roundPixels, x, y), "pixel (\(x), \(y)) changed")
                }
            }
        }
        #expect(coveredByRoundEnds > 500, "guards the test: it saw where round ends reach")
    }

    @Test func thickQuadraticCurvesAreCutSquareToTheirEndTangents() throws {
        // Starts heading right, ends heading down (screen y grows downwards in the test view).
        let p0 = SIMD2<Float>(40.5, 50.5), p1 = SIMD2<Float>(190.5, 50.5), p2 = SIMD2<Float>(190.5, 180.5)
        try expectFlatCurveEnds(kernel: "transformAndBinQuadratic", curve: { (caps: UInt32) -> QuadraticSeg3D in
            var curve = QuadraticSeg3D()
            curve.pathID = 1
            curve.p0_world = clip(p0); curve.p1_world = clip(p1); curve.p2_world = clip(p2)
            curve.halfWidthStartPx = 30; curve.halfWidthEndPx = 30
            curve.noiseFloor = 1
            curve.colorStartCenter = white; curve.colorEndCenter = white
            curve.capFlags = caps
            return curve
        }, start: p0, end: p2, startOut: [-1, 0], endOut: [0, 1], halfWidth: 30)
    }

    @Test func thickCubicCurvesAreCutSquareToTheirEndTangents() throws {
        let p0 = SIMD2<Float>(40.5, 50.5), p1 = SIMD2<Float>(120.5, 50.5)
        let p2 = SIMD2<Float>(190.5, 100.5), p3 = SIMD2<Float>(190.5, 180.5)
        try expectFlatCurveEnds(kernel: "transformAndBinCubic", curve: { (caps: UInt32) -> CubicSeg3D in
            var curve = CubicSeg3D()
            curve.pathID = 1
            curve.p0_world = clip(p0); curve.p1_world = clip(p1); curve.p2_world = clip(p2); curve.p3_world = clip(p3)
            curve.halfWidthStartPx = 30; curve.halfWidthEndPx = 30
            curve.noiseFloor = 1
            curve.colorStartCenter = white; curve.colorEndCenter = white
            curve.capFlags = caps
            return curve
        }, start: p0, end: p3, startOut: [-1, 0], endOut: [0, 1], halfWidth: 30)
    }

    @Test func aCurveWhoseFirstControlPointSitsOnItsStartTakesTheNextOne() throws {
        // p1 == p0: the tangent at the start points to p2.
        let p0 = SIMD2<Float>(40.5, 50.5), p2 = SIMD2<Float>(120.5, 110.5), p3 = SIMD2<Float>(190.5, 180.5)
        var curve = CubicSeg3D()
        curve.pathID = 1
        curve.p0_world = clip(p0); curve.p1_world = clip(p0); curve.p2_world = clip(p2); curve.p3_world = clip(p3)
        curve.halfWidthStartPx = 4; curve.halfWidthEndPx = 4
        curve.noiseFloor = 1
        curve.colorStartCenter = white; curve.colorEndCenter = white
        curve.capFlags = LINE_CAP_FLAT_START
        let segs = try LineTransformHarness.run(kernel: "transformAndBinCubic", segments: [curve], mvp: matrix_identity_float4x4)
        let seg = try #require(segs.first)
        #expect(simd_distance(SIMD2<Float>(seg.flatStart.z, seg.flatStart.w), -simd_normalize(p2 - p0)) < 1e-4)
        #expect(seg.flatEndRadius.y == 0, "round end")
    }
}

struct LineCapTests {

    // MARK: Line

    @Test func linesAreRoundAtBothEndsByDefault() {
        let line = Line(startPoint: [0, 0, 0], endPoint: [1, 0, 0])
        #expect(line.lineCapStart == .round && line.lineCapEnd == .round)
        #expect(line.shaderCapFlags == 0)
    }

    @Test func eachFlatEndSetsItsOwnShaderFlag() {
        var line = Line(startPoint: [0, 0, 0], endPoint: [1, 0, 0])
        line.lineCapStart = .flat
        #expect(line.shaderCapFlags == LINE_CAP_FLAT_START)
        line.lineCapStart = .round
        line.lineCapEnd = .flat
        #expect(line.shaderCapFlags == LINE_CAP_FLAT_END)
        line = line.setLineCaps(.flat)
        #expect(line.shaderCapFlags == LINE_CAP_FLAT_START | LINE_CAP_FLAT_END)
        #expect(createShaderLinearSeg(colorParams: line.shaderColors.params, line: line).capFlags
                == LINE_CAP_FLAT_START | LINE_CAP_FLAT_END)
    }

    @Test func subdividedLinesKeepTheirOuterCapsAndJoinRound() {
        var line = Line(startPoint: [0, 0, 0], endPoint: [1, 0, 0])
        line = line.setLineCaps(.flat)
        let (first, second) = line.subdivide(at: 0.5)
        #expect(first.lineCapStart == .flat && first.lineCapEnd == .round)
        #expect(second.lineCapStart == .round && second.lineCapEnd == .flat)
    }

    @Test func changingOnlyACapIsAValueChangeOfALinesInput() {
        let line = Line(startPoint: [0, 0, 0], endPoint: [1, 0, 0])
        let input = SceneInput(name: "Lines", type: .lines, value: [line])
        let before = input.historyCount
        var flat = line
        flat.lineCapEnd = .flat
        input.value = [flat]
        #expect(input.historyCount == before + 1)
    }

    // MARK: Cube scene

    @Test func cubeLinesAreRoundByDefault() {
        let lines = cubeLines()
        #expect(!lines.isEmpty)
        #expect(lines.allSatisfy { $0.lineCapStart == .round && $0.lineCapEnd == .round })
    }

    @Test func cubeLineCapMakesBothEndsOfEveryLineFlat() {
        let lines = cubeLines(["Line cap": "flat", "Line Gap": 0.4])
        #expect(!lines.isEmpty)
        #expect(lines.allSatisfy { $0.lineCapStart == .flat && $0.lineCapEnd == .flat })
    }

    // MARK: Live coding

    private func evaluate(_ script: String) throws -> (JSContext, JSValue) {
        let context = try #require(JSContext())
        context.evaluateScript(JSHelperClasses)
        let value = try #require(context.evaluateScript(script))
        return (context, value)
    }

    @Test func scriptLinesCarryTheirCapsIntoTheLinesInput() throws {
        let (context, value) = try evaluate("""
        var flatEnd = new Line(new Vec3(0, 0, 0), new Vec3(1, 0, 0));
        flatEnd.lineCapEnd = 'flat';
        [
            flatEnd.toJSON(),
            new Line(new Vec3(0, 1, 0), new Vec3(1, 1, 0)).setLineCaps('flat').toJSON(),
            new Line(new Vec3(0, 2, 0), new Vec3(1, 2, 0)).setLineCaps('flat', 'round').toJSON(),
            new Line(new Vec3(0, 3, 0), new Vec3(1, 3, 0)).toJSON()
        ]
        """)
        #expect(context.exception == nil)
        let array = try #require(value.toArray())
        let output = try #require(StateValue.fromJSONValue(array))

        let input = SceneInput(name: "Lines", type: .lines, value: [Line]())
        ScriptInputApplier.apply(key: "Lines", value: output, current: input.toStateValue(),
                                 inputsByName: ["Lines": input], warningCache: ScriptOutputWarningCache())
        let lines = try #require(input.value as? [Line])
        try #require(lines.count == 4)
        #expect(lines[0].lineCapStart == .round && lines[0].lineCapEnd == .flat)
        #expect(lines[1].lineCapStart == .flat && lines[1].lineCapEnd == .flat)
        #expect(lines[2].lineCapStart == .flat && lines[2].lineCapEnd == .round)
        #expect(lines[3].lineCapStart == .round && lines[3].lineCapEnd == .round)

        // The input's state, as a script sees it, round-trips the caps.
        guard case .lineSegments(let segments) = input.toStateValue().value else {
            Issue.record("Lines input is not line segments")
            return
        }
        #expect(segments[0].lineCapStart == "round" && segments[0].lineCapEnd == "flat")
        let json = try #require(StateValue(value: .lineSegments(segments)).toJSONValue() as? [[String: Any]])
        #expect(json[2]["lineCapStart"] as? String == "flat")
        #expect(json[2]["lineCapEnd"] as? String == "round")
    }

    @Test func scriptLineWithAnUnknownCapThrowsANamedError() throws {
        let (context, _) = try evaluate("""
        var l = new Line(new Vec3(0, 0, 0), new Vec3(1, 0, 0));
        l.lineCapEnd = 'square';
        l.toJSON();
        """)
        let message = try #require(context.exception?.toString())
        #expect(message.contains("lineCapEnd") && message.contains("square"))
    }
}
