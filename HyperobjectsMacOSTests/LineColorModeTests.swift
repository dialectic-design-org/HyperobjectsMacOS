//
//  LineColorModeTests.swift
//  HyperobjectsMacOSTests
//
//  Line colour modes: the camera-distance sigmoid, what a Line hands the shader, and how the
//  Cube scene and live-coding scripts set the mode.
//

import Testing
import Foundation
import JavaScriptCore
import SwiftUI
import simd
@testable import HyperobjectsMacOS

struct LineColorModeTests {
    let red = SIMD4<Float>(1, 0, 0, 1)
    let blue = SIMD4<Float>(0, 0, 1, 1)

    // MARK: Sigmoid

    @Test func distanceSigmoidIsExactlyNearAtTheCameraAndFarFromTheFarDistanceOn() {
        for (steepness, offset): (Float, Float) in [(6, 0.5), (1, 0.2), (30, 0.9), (0.5, 0), (12, 1)] {
            #expect(cameraDistanceSigmoid(0, steepness: steepness, offset: offset) == 0)
            #expect(cameraDistanceSigmoid(-0.5, steepness: steepness, offset: offset) == 0)
            #expect(isClose(cameraDistanceSigmoid(1, steepness: steepness, offset: offset), 1, tolerance: 1e-5))
            #expect(isClose(cameraDistanceSigmoid(3, steepness: steepness, offset: offset), 1, tolerance: 1e-5))
        }
    }

    @Test func distanceSigmoidRisesMonotonicallyWithItsMidpointAtTheOffset() {
        #expect(isClose(cameraDistanceSigmoid(0.5, steepness: 6, offset: 0.5), 0.5, tolerance: 1e-5))
        #expect(cameraDistanceSigmoid(0.3, steepness: 12, offset: 0.3) < cameraDistanceSigmoid(0.3, steepness: 12, offset: 0.2))
        for (steepness, offset): (Float, Float) in [(6, 0.5), (20, 0.1), (20, 0.9), (3, -0.4), (3, 1.4)] {
            var previous: Float = 0
            for i in 1...100 {
                let value = cameraDistanceSigmoid(Float(i) / 100, steepness: steepness, offset: offset)
                #expect(value >= previous, "k \(steepness), offset \(offset) at \(i)")
                previous = value
            }
        }
    }

    @Test func distanceSigmoidStaysFiniteForFlatSteepAndNegativeSteepness() {
        for u: Float in [0.1, 0.4, 0.8] {
            #expect(isClose(cameraDistanceSigmoid(u, steepness: 0, offset: 0.3), u), "flat is linear")
            #expect(isClose(cameraDistanceSigmoid(u, steepness: -6, offset: 0.3), cameraDistanceSigmoid(u, steepness: 6, offset: 0.3)))
            for (steepness, offset): (Float, Float) in [(150, 1.5), (150, -0.5), (1e6, -3), (1e6, 4), (80, 0.5)] {
                let value = cameraDistanceSigmoid(u, steepness: steepness, offset: offset)
                #expect(value.isFinite && value >= 0 && value <= 1, "k \(steepness), offset \(offset)")
            }
        }
    }

    @Test func veryHighSteepnessIsAHardStepAtTheOffset() {
        for steepness: Float in [1e4, 1e6, .infinity] {
            #expect(cameraDistanceSigmoid(0.499, steepness: steepness, offset: 0.5) < 1e-3)
            #expect(isClose(cameraDistanceSigmoid(0.5, steepness: steepness, offset: 0.5), 0.5))
            #expect(cameraDistanceSigmoid(0.501, steepness: steepness, offset: 0.5) > 0.999)
            #expect(cameraDistanceSigmoid(0.2, steepness: steepness, offset: 0.25) < 1e-3)
            #expect(cameraDistanceSigmoid(0.3, steepness: steepness, offset: 0.25) > 0.999)

            // A midpoint outside the range moves the step to the end of the range; the ends stay exact.
            for offset: Float in [-3, -0.2, 1.2, 50] {
                #expect(cameraDistanceSigmoid(0, steepness: steepness, offset: offset) == 0)
                #expect(cameraDistanceSigmoid(1, steepness: steepness, offset: offset) == 1)
                for u: Float in [0.001, 0.3, 0.7, 0.999] {
                    let value = cameraDistanceSigmoid(u, steepness: steepness, offset: offset)
                    #expect(value.isFinite && value >= 0 && value <= 1, "k \(steepness), offset \(offset), u \(u)")
                }
            }
        }
    }

    @Test func pixelSizeCapsTheSteepnessSoTheEdgeStaysAPixelWide() {
        // One pixel is 0.01 in u: the steepest curve allowed is k = 400, whose central band
        // (12% ... 88%) is one pixel wide. Half a pixel past the edge is logistic(2) = 0.881.
        #expect(isClose(cameraDistanceSigmoid(0.505, steepness: 1e6, offset: 0.5, uPerPixel: 0.01), 1 / (1 + exp(-2))))
        // A curve gentler than the cap is unchanged.
        #expect(cameraDistanceSigmoid(0.6, steepness: 6, offset: 0.5, uPerPixel: 0.01)
                == cameraDistanceSigmoid(0.6, steepness: 6, offset: 0.5))
    }

    @Test func distanceSettingsAreMadeFiniteForTheShader() {
        let infinite = LineDistanceColoring(farDistance: .infinity, steepness: .infinity, offset: .nan).shaderParams
        #expect(infinite.farDistance == 1e6 && infinite.steepness == 1e6 && infinite.offset == 0.5)
        let negative = LineDistanceColoring(farDistance: -1, steepness: -.infinity, offset: -.infinity).shaderParams
        #expect(negative.farDistance == 1e-4 && negative.steepness == -1e6 && negative.offset == -100)
        let normal = LineDistanceColoring(farDistance: 12, steepness: 2000, offset: 0.3).shaderParams
        #expect(normal.farDistance == 12 && normal.steepness == 2000 && normal.offset == 0.3)
    }

    @Test func cubeSteepnessBeyondTheSliderRangeReachesTheLines() {
        let lines = cubeLines(["Line color mode": "cameraDistance", "Distance steepness": 2000.0])
        #expect(!lines.isEmpty)
        #expect(lines.allSatisfy { $0.distanceColoring.steepness == 2000 })
    }

    // MARK: Line

    @Test func lineColorParamsMatchTheSharedHeaderLayout() {
        #expect(MemoryLayout<LineColorParams>.size == 16)
        #expect(LineColorMode.endpointGradient.shaderValue == LINE_COLOR_MODE_ENDPOINT_GRADIENT)
        #expect(LineColorMode.cameraDistance.shaderValue == LINE_COLOR_MODE_CAMERA_DISTANCE)
    }

    @Test func linesDefaultToTheEndpointGradient() {
        var line = Line(startPoint: [0, 0, 0], endPoint: [1, 0, 0])
        line = line.setBasicEndPointColors(startColor: red, endColor: blue)
        let colors = line.shaderColors

        #expect(line.colorMode == .endpointGradient)
        #expect(colors.start == red && colors.end == blue)
        #expect(colors.params.mode == LINE_COLOR_MODE_ENDPOINT_GRADIENT)
    }

    @Test func cameraDistanceLinesSendTheirNearAndFarColoursToTheShader() {
        var line = Line(startPoint: [0, 0, 0], endPoint: [1, 0, 0])
        line = line.setBasicEndPointColors(startColor: [0, 1, 0, 1], endColor: [0, 1, 0, 1])
        line = line.setCameraDistanceColors(LineDistanceColoring(nearColor: red, farColor: blue, farDistance: 12, steepness: 3, offset: 0.25))
        let colors = line.shaderColors

        #expect(line.colorMode == .cameraDistance)
        #expect(colors.start == red && colors.end == blue)
        #expect(colors.params.mode == LINE_COLOR_MODE_CAMERA_DISTANCE)
        #expect(colors.params.farDistance == 12 && colors.params.steepness == 3 && colors.params.offset == 0.25)
    }

    // MARK: Cube scene

    @Test func cubeLinesUseTheEndpointGradientByDefault() {
        let lines = cubeLines()
        #expect(!lines.isEmpty)
        #expect(lines.allSatisfy { $0.colorMode == .endpointGradient })
    }

    @Test func cubeLineColorModeSwitchesEveryLineToCameraDistance() {
        let lines = cubeLines([
            "Line color mode": "cameraDistance",
            "Near color": Color(red: 1, green: 0, blue: 0),
            "Far color": Color(red: 0, green: 0, blue: 1),
            "Far distance": 12.0,
            "Distance steepness": 3.0,
            "Distance offset": 0.25
        ])
        #expect(!lines.isEmpty)
        for line in lines {
            #expect(line.colorMode == .cameraDistance)
            #expect(isClose(line.distanceColoring.nearColor, red))
            #expect(isClose(line.distanceColoring.farColor, blue))
            #expect(line.distanceColoring.farDistance == 12)
            #expect(line.distanceColoring.steepness == 3)
            #expect(line.distanceColoring.offset == 0.25)
        }
    }

    @Test func cubeBrightnessAndSaturationApplyToTheNearAndFarColours() {
        let distanceMode: [String: Any] = [
            "Line color mode": "cameraDistance",
            "Near color": Color(red: 1, green: 0, blue: 0, opacity: 0.5),
            "Far color": Color(red: 0, green: 0, blue: 1),
            "Brightness delay": 0.0,
            "Saturation delay": 0.0
        ]
        // Brightness scales HSL lightness: pure red (l = 0.5) at half brightness is (0.5, 0, 0).
        let dimmed = cubeLines(distanceMode.merging(["Brightness": 0.5]) { $1 })
        #expect(!dimmed.isEmpty)
        for line in dimmed {
            #expect(isClose(line.distanceColoring.nearColor, SIMD4<Float>(0.5, 0, 0, 0.5)), "alpha is kept")
            #expect(isClose(line.distanceColoring.farColor, SIMD4<Float>(0, 0, 0.5, 1)))
        }
        // No saturation leaves the lightness: grey.
        let grey = cubeLines(distanceMode.merging(["Saturation": 0.0]) { $1 })
        for line in grey {
            #expect(isClose(line.distanceColoring.nearColor, SIMD4<Float>(0.5, 0.5, 0.5, 0.5)))
            #expect(isClose(line.distanceColoring.farColor, SIMD4<Float>(0.5, 0.5, 0.5, 1)))
        }
    }

    @Test func cubeDistanceSettingsFollowTheirDelaysPerLoopCube() {
        let bank = SceneInputBank(inputs: makeCubeSceneInputs())
        bank.getInputWithName(name: "Line color mode").value = "cameraDistance"
        bank.getInputWithName(name: "Outer Loop Cubes Count").value = 4
        let settings: [(name: String, old: Double, new: Double)] = [
            ("Far distance", 5, 20), ("Distance steepness", 2, 12), ("Distance offset", 0.2, 0.7)
        ]
        for setting in settings {
            bank.getInputWithName(name: "\(setting.name) delay").value = 1.0
            let input = bank.getInputWithName(name: setting.name)
            input.value = setting.old
            input.collapseHistoryToCurrentValue()
        }
        // History only grows forward in time, so the old values need to be really older.
        Thread.sleep(forTimeInterval: 0.5)
        for setting in settings {
            bank.getInputWithName(name: setting.name).value = setting.new
        }

        // The four cubes have cubeTime 0.25 ... 1, so with a 1 s delay the first cube looks
        // 0.25 s back (closest to the new values) and the last cube 1 s back (the old values).
        let lines = CubeGenerator.generateLines(inputs: resolvedInputs(bank), inputSource: bank)
        let first = lines.first?.distanceColoring
        let last = lines.last?.distanceColoring
        #expect(first?.farDistance == 20 && last?.farDistance == 5)
        #expect(first?.steepness == 12 && last?.steepness == 2)
        #expect(first?.offset == 0.7 && last?.offset == 0.2)
    }

    // MARK: Live coding

    private func evaluate(_ script: String) throws -> (JSContext, JSValue) {
        let context = try #require(JSContext())
        context.evaluateScript(JSHelperClasses)
        let value = try #require(context.evaluateScript(script))
        return (context, value)
    }

    @Test func scriptLinesCarryTheirColorModeIntoTheLinesInput() throws {
        let (context, value) = try evaluate("""
        [
            new Line(new Vec3(0, 0, 0), new Vec3(1, 0, 0))
                .setCameraDistanceColors([1, 0, 0, 1], [0, 0, 1, 1], 12, 3, 0.25).toJSON(),
            new Line(new Vec3(0, 1, 0), new Vec3(1, 1, 0), 1, 1, [0, 1, 0, 1], [0, 1, 0, 1]).toJSON()
        ]
        """)
        #expect(context.exception == nil)
        let array = try #require(value.toArray())
        let output = try #require(StateValue.fromJSONValue(array))

        let input = SceneInput(name: "Lines", type: .lines, value: [Line]())
        ScriptInputApplier.apply(key: "Lines", value: output, current: input.toStateValue(),
                                 inputsByName: ["Lines": input], warningCache: ScriptOutputWarningCache())
        let lines = try #require(input.value as? [Line])
        try #require(lines.count == 2)

        #expect(lines[0].colorMode == .cameraDistance)
        #expect(lines[0].distanceColoring == LineDistanceColoring(nearColor: red, farColor: blue, farDistance: 12, steepness: 3, offset: 0.25))
        #expect(lines[1].colorMode == .endpointGradient)
        #expect(lines[1].colorStart == SIMD4<Float>(0, 1, 0, 1))

        // The input's state, as a script sees it, round-trips the mode.
        guard case .lineSegments(let segments) = input.toStateValue().value else {
            Issue.record("Lines input is not line segments")
            return
        }
        #expect(segments[0].colorMode == "cameraDistance")
        #expect(segments[0].farDistance == 12)
    }

    @Test func scriptLineWithAnUnknownColorModeThrowsANamedError() throws {
        let (context, _) = try evaluate("""
        var l = new Line(new Vec3(0, 0, 0), new Vec3(1, 0, 0));
        l.colorMode = 'depth';
        l.toJSON();
        """)
        let message = try #require(context.exception?.toString())
        #expect(message.contains("endpointGradient") && message.contains("depth"))
    }
}
