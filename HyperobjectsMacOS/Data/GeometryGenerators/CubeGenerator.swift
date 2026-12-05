//
//  CubeGenerator.swift
//  HyperobjectsMacOS
//
//  Created by Erwin Hoogerwoord on 06/11/2024.
//

import Foundation
import simd
import SwiftUI

class CubeGenerator: CachedGeometryGenerator {
    init() {
        super.init(name: "Cube Generator", inputDependencies: [CachedGeometryGenerator.allSceneInputsSentinel])
    }

    override func generateGeometriesFromInputs(inputs: [String : Any], withScene scene: GeometriesSceneBase) -> [any Geometry] {
        return Self.generateLines(inputs: inputs, inputSource: scene)
    }

    /// Generates one cube construct. `inputs` holds the current (audio-combined) values;
    /// `inputSource` provides the inputs themselves for history lookups (delays). The source is
    /// the Cube scene, or the `SceneInputBank` of a scripted `Cube` object.
    static func generateLines(inputs: [String: Any], inputSource: SceneInputProviding) -> [Line] {
        var lines: [Line] = []


        let startColor = colorFromInputs(inputs, name: "Color start")
        let endColor = colorFromInputs(inputs, name: "Color end")
        let colorScale = ColorScale(colors: [startColor, endColor], mode: .hsl)

        let sceneRotationX = floatFromInputs(inputs, name: "Scene Rotation X")
        let sceneRotationY = floatFromInputs(inputs, name: "Scene Rotation Y")
        let sceneRotationZ = floatFromInputs(inputs, name: "Scene Rotation Z")

        let colorMode = stringFromInputs(inputs, name: "Color mode")
        let isRGBColorMode = (colorMode == "RGB")

        let lineColorMode = LineColorMode(rawValue: stringFromInputs(inputs, name: "Line color mode")) ?? .endpointGradient
        let lineCap = LineCap(rawValue: stringFromInputs(inputs, name: "Line cap")) ?? .round
        let nearColor = colorFromInputs(inputs, name: "Near color").toSIMD4()
        let farColor = colorFromInputs(inputs, name: "Far color").toSIMD4()
        let farDistanceInput = inputSource.getInputWithName(name: "Far distance")
        let farDistanceInputDelay = inputSource.getInputWithName(name: "Far distance delay")
        let distanceSteepnessInput = inputSource.getInputWithName(name: "Distance steepness")
        let distanceSteepnessInputDelay = inputSource.getInputWithName(name: "Distance steepness delay")
        let distanceOffsetInput = inputSource.getInputWithName(name: "Distance offset")
        let distanceOffsetInputDelay = inputSource.getInputWithName(name: "Distance offset delay")

        /// `input` as it was `delay` seconds × `cubeTime` ago, like the other delayed inputs.
        func delayedValue(_ input: SceneInput, delay: SceneInput, cubeTime: Float) -> Float {
            let delaySeconds = ensureValueIsFloat(delay.getHistoryValue(millisecondsAgo: 0))
            return ensureValueIsFloat(input.getHistoryValue(millisecondsAgo: Double(delaySeconds * cubeTime) * 1000))
        }

        let size = floatFromInputs(inputs, name: "Size")
        let facesOffsetInput = inputSource.getInputWithName(name: "Face offset")
        let facesOffsetInputDelay = inputSource.getInputWithName(name: "Face offset delay")
        let facesOffsetInputOuterLoopDelay = inputSource.getInputWithName(name: "Face offset Outer Loop delay")
        let facesOffsetInputInnerLoopDelay = inputSource.getInputWithName(name: "Face offset Inner Loop delay")

        let outerLoopCubesCount: Int = intFromInputs(inputs, name: "Outer Loop Cubes Count")// 1 to 100
        let innerLoopCubesCount: Int = intFromInputs(inputs, name: "Inner Loop Cubes Count")


        let innerCubesScalingInput = inputSource.getInputWithName(name: "InnerCubesScaling")
        let innerCubesScalingInputOuterLoop = inputSource.getInputWithName(name: "InnerCubesScaling Outer Loop")
        let innerCubesScalingInputInnerLoop = inputSource.getInputWithName(name: "InnerCubesScaling Inner Loop")
        let innerCubesScalingDelay = inputSource.getInputWithName(name: "InnerCubesScaling delay")
        let innerCubesScalingOuterLoopDelay = inputSource.getInputWithName(name: "InnerCubesScaling Outer Loop delay")
        let innerCubesScalingInnerLoopDelay = inputSource.getInputWithName(name: "InnerCubesScaling Inner Loop delay")

        let rotationXInput = inputSource.getInputWithName(name: "Rotation X")
        let rotationXInputDelay = inputSource.getInputWithName(name: "Rotation X Delay")
        let rotationXOffsetInput = inputSource.getInputWithName(name: "Rotation X Offset")
        let rotationXOffsetInputDelay = inputSource.getInputWithName(name: "Rotation X Offset Delay")

        let rotationYInput = inputSource.getInputWithName(name: "Rotation Y")
        let rotationYInputDelay = inputSource.getInputWithName(name: "Rotation Y Delay")
        let rotationYOffsetInput = inputSource.getInputWithName(name: "Rotation Y Offset")
        let rotationYOffsetInputDelay = inputSource.getInputWithName(name: "Rotation Y Offset Delay")

        let rotationZInput = inputSource.getInputWithName(name: "Rotation Z")
        let rotationZInputDelay = inputSource.getInputWithName(name: "Rotation Z Delay")
        let rotationZOffsetInput = inputSource.getInputWithName(name: "Rotation Z Offset")
        let rotationZOffsetInputDelay = inputSource.getInputWithName(name: "Rotation Z Offset Delay")


        let positionXInput = inputSource.getInputWithName(name: "Position X")
        let positionYInput = inputSource.getInputWithName(name: "Position Y")
        let positionZInput = inputSource.getInputWithName(name: "Position Z")
        let positionXDelay = floatFromInputs(inputs, name: "Position X delay")
        let positionYDelay = floatFromInputs(inputs, name: "Position Y delay")
        let positionZDelay = floatFromInputs(inputs, name: "Position Z delay")

        // Pivot of the cube's own rotation, relative to the centre of each loop cube.
        let rotationOrigin = SIMD3<Float>(floatFromInputs(inputs, name: "Rotation Origin X"),
                                          floatFromInputs(inputs, name: "Rotation Origin Y"),
                                          floatFromInputs(inputs, name: "Rotation Origin Z"))

        let lineWidthInput = inputSource.getInputWithName(name: "LineWidth")
        let lineWidthInputDelay = inputSource.getInputWithName(name: "LineWidth delay")
        let lineWidthInputOuterLoopDelay = inputSource.getInputWithName(name: "LineWidth Outer Loop delay")
        let lineWidthInputInnerLoopDelay = inputSource.getInputWithName(name: "LineWidth Inner Loop delay")

        
        let lineLengthInput = inputSource.getInputWithName(name: "Line Length")
        let lineLengthInputDelay = inputSource.getInputWithName(name: "Line Length delay")
        
        let lineOffsetInput = inputSource.getInputWithName(name: "Line Offset")
        let lineOffsetInputDelay = inputSource.getInputWithName(name: "Line Offset delay")
        
        let lineGapInput = inputSource.getInputWithName(name: "Line Gap")
        let lineGapInputDelay = inputSource.getInputWithName(name: "Line Gap delay")
        
        
        let widthInput = inputSource.getInputWithName(name: "Width")
        let widthInputDelay = inputSource.getInputWithName(name: "Width delay")
        let widthInputOuterLoopDelay = inputSource.getInputWithName(name: "Width Outer Loop delay")
        let widthInputInnerLoopDelay = inputSource.getInputWithName(name: "Width Inner Loop delay")

        let heightInput = inputSource.getInputWithName(name: "Height")
        let heightInputDelay = inputSource.getInputWithName(name: "Height delay")
        let heightInputOuterLoopDelay = inputSource.getInputWithName(name: "Height Outer Loop delay")
        let heightInputInnerLoopDelay = inputSource.getInputWithName(name: "Height Inner Loop delay")

        let depthInput = inputSource.getInputWithName(name: "Depth")
        let depthInputDelay = inputSource.getInputWithName(name: "Depth delay")
        let depthInputOuterLoopDelay = inputSource.getInputWithName(name: "Depth Outer Loop delay")
        let depthInputInnerLoopDelay = inputSource.getInputWithName(name: "Depth Inner Loop delay")


        // Outer loop cubes
        let outerLoopCubesSpreadXInput = inputSource.getInputWithName(name: "Outer Loop Cubes spread x")
        let outerLoopCubesSpreadXInputDelay = inputSource.getInputWithName(name: "Outer Loop Cubes spread x delay")
        let outerLoopCubesSpreadXInputOuterLoopDelay = inputSource.getInputWithName(name: "Outer Loop Cubes spread x Outer Loop delay")
        let outerLoopCubesSpreadXInputInnerLoopDelay = inputSource.getInputWithName(name: "Outer Loop Cubes spread x Inner Loop delay")

        let outerLoopCubesSpreadYInput = inputSource.getInputWithName(name: "Outer Loop Cubes spread y")
        let outerLoopCubesSpreadYInputDelay = inputSource.getInputWithName(name: "Outer Loop Cubes spread y delay")
        let outerLoopCubesSpreadYInputOuterLoopDelay = inputSource.getInputWithName(name: "Outer Loop Cubes spread y Outer Loop delay")
        let outerLoopCubesSpreadYInputInnerLoopDelay = inputSource.getInputWithName(name: "Outer Loop Cubes spread y Inner Loop delay")

        let outerLoopCubesSpreadZInput = inputSource.getInputWithName(name: "Outer Loop Cubes spread z")
        let outerLoopCubesSpreadZInputDelay = inputSource.getInputWithName(name: "Outer Loop Cubes spread z delay")
        let outerLoopCubesSpreadZInputOuterLoopDelay = inputSource.getInputWithName(name: "Outer Loop Cubes spread z Outer Loop delay")
        let outerLoopCubesSpreadZInputInnerLoopDelay = inputSource.getInputWithName(name: "Outer Loop Cubes spread z Inner Loop delay")


        // Inner loop cubes
        let innerLoopCubesSpreadXInput = inputSource.getInputWithName(name: "Inner Loop Cubes spread x")
        let innerLoopCubesSpreadXInputDelay = inputSource.getInputWithName(name: "Inner Loop Cubes spread x delay")
        let innerLoopCubesSpreadXInputOuterLoopDelay = inputSource.getInputWithName(name: "Inner Loop Cubes spread x Outer Loop delay")
        let innerLoopCubesSpreadXInputInnerLoopDelay = inputSource.getInputWithName(name: "Inner Loop Cubes spread x Inner Loop delay")

        let innerLoopCubesSpreadYInput = inputSource.getInputWithName(name: "Inner Loop Cubes spread y")
        let innerLoopCubesSpreadYInputDelay = inputSource.getInputWithName(name: "Inner Loop Cubes spread y delay")
        let innerLoopCubesSpreadYInputOuterLoopDelay = inputSource.getInputWithName(name: "Inner Loop Cubes spread y Outer Loop delay")
        let innerLoopCubesSpreadYInputInnerLoopDelay = inputSource.getInputWithName(name: "Inner Loop Cubes spread y Inner Loop delay")

        let innerLoopCubesSpreadZInput = inputSource.getInputWithName(name: "Inner Loop Cubes spread z")
        let innerLoopCubesSpreadZInputDelay = inputSource.getInputWithName(name: "Inner Loop Cubes spread z delay")
        let innerLoopCubesSpreadZInputOuterLoopDelay = inputSource.getInputWithName(name: "Inner Loop Cubes spread z Outer Loop delay")
        let innerLoopCubesSpreadZInputInnerLoopDelay = inputSource.getInputWithName(name: "Inner Loop Cubes spread z Inner Loop delay")


        // Wave function inputs
        let waveAmplituteOuterLoopTranslateXInput = inputSource.getInputWithName(name: "Wave Amplitude Outer Loop translate x")
        let waveFrequencyOuterLoopTranslateXInput = inputSource.getInputWithName(name: "Wave Frequency Outer Loop translate x")
        let waveOffsetOuterLoopTranslateXInput = inputSource.getInputWithName(name: "Wave Offset Outer Loop translate x")

        let waveAmplituteOuterLoopTranslateYInput = inputSource.getInputWithName(name: "Wave Amplitude Outer Loop translate y")
        let waveFrequencyOuterLoopTranslateYInput = inputSource.getInputWithName(name: "Wave Frequency Outer Loop translate y")
        let waveOffsetOuterLoopTranslateYInput = inputSource.getInputWithName(name: "Wave Offset Outer Loop translate y")

        let waveAmplituteOuterLoopTranslateZInput = inputSource.getInputWithName(name: "Wave Amplitude Outer Loop translate z")
        let waveFrequencyOuterLoopTranslateZInput = inputSource.getInputWithName(name: "Wave Frequency Outer Loop translate z")
        let waveOffsetOuterLoopTranslateZInput = inputSource.getInputWithName(name: "Wave Offset Outer Loop translate z")

        let waveAmplituteInnerLoopTranslateXInput = inputSource.getInputWithName(name: "Wave Amplitude Inner Loop translate x")
        let waveFrequencyInnerLoopTranslateXInput = inputSource.getInputWithName(name: "Wave Frequency Inner Loop translate x")
        let waveOffsetInnerLoopTranslateXInput = inputSource.getInputWithName(name: "Wave Offset Inner Loop translate x")

        let waveAmplituteInnerLoopTranslateYInput = inputSource.getInputWithName(name: "Wave Amplitude Inner Loop translate y")
        let waveFrequencyInnerLoopTranslateYInput = inputSource.getInputWithName(name: "Wave Frequency Inner Loop translate y")
        let waveOffsetInnerLoopTranslateYInput = inputSource.getInputWithName(name: "Wave Offset Inner Loop translate y")

        let waveAmplituteInnerLoopTranslateZInput = inputSource.getInputWithName(name: "Wave Amplitude Inner Loop translate z")
        let waveFrequencyInnerLoopTranslateZInput = inputSource.getInputWithName(name: "Wave Frequency Inner Loop translate z")
        let waveOffsetInnerLoopTranslateZInput = inputSource.getInputWithName(name: "Wave Offset Inner Loop translate z")



        let waveAmlitudeOuterLoopWidth = inputSource.getInputWithName(name: "Wave Amplitude Outer Loop Width")
        let waveFrequencyOuterLoopWidth = inputSource.getInputWithName(name: "Wave Frequency Outer Loop Width")
        let waveOffsetOuterLoopWidth = inputSource.getInputWithName(name: "Wave Offset Outer Loop Width")

        let waveAmlitudeInnerLoopWidth = inputSource.getInputWithName(name: "Wave Amplitude Inner Loop Width")
        let waveFrequencyInnerLoopWidth = inputSource.getInputWithName(name: "Wave Frequency Inner Loop Width")
        let waveOffsetInnerLoopWidth = inputSource.getInputWithName(name: "Wave Offset Inner Loop Width")

        let waveAmplitudeOuterLoopHeight = inputSource.getInputWithName(name: "Wave Amplitude Outer Loop Height")
        let waveFrequencyOuterLoopHeight = inputSource.getInputWithName(name: "Wave Frequency Outer Loop Height")
        let waveOffsetOuterLoopHeight = inputSource.getInputWithName(name: "Wave Offset Outer Loop Height")

        let waveAmplitudeInnerLoopHeight = inputSource.getInputWithName(name: "Wave Amplitude Inner Loop Height")
        let waveFrequencyInnerLoopHeight = inputSource.getInputWithName(name: "Wave Frequency Inner Loop Height")
        let waveOffsetInnerLoopHeight = inputSource.getInputWithName(name: "Wave Offset Inner Loop Height")

        let waveAmplitudeOuterLoopDepth = inputSource.getInputWithName(name: "Wave Amplitude Outer Loop Depth")
        let waveFrequencyOuterLoopDepth = inputSource.getInputWithName(name: "Wave Frequency Outer Loop Depth")
        let waveOffsetOuterLoopDepth = inputSource.getInputWithName(name: "Wave Offset Outer Loop Depth")

        let waveAmplitudeInnerLoopDepth = inputSource.getInputWithName(name: "Wave Amplitude Inner Loop Depth")
        let waveFrequencyInnerLoopDepth = inputSource.getInputWithName(name: "Wave Frequency Inner Loop Depth")
        let waveOffsetInnerLoopDepth = inputSource.getInputWithName(name: "Wave Offset Inner Loop Depth")


        let redStartInput = inputSource.getInputWithName(name: "Red start")
        let redStartDelayInput = inputSource.getInputWithName(name: "Red start delay")
        let greenStartInput = inputSource.getInputWithName(name: "Green start")
        let greenStartDelayInput = inputSource.getInputWithName(name: "Green start delay")
        let blueStartInput = inputSource.getInputWithName(name: "Blue start")
        let blueStartDelayInput = inputSource.getInputWithName(name: "Blue start delay")

        let redEndInput = inputSource.getInputWithName(name: "Red end")
        let redEndDelayInput = inputSource.getInputWithName(name: "Red end delay")
        let greenEndInput = inputSource.getInputWithName(name: "Green end")
        let greenEndDelayInput = inputSource.getInputWithName(name: "Green end delay")
        let blueEndInput = inputSource.getInputWithName(name: "Blue end")
        let blueEndDelayInput = inputSource.getInputWithName(name: "Blue end delay")


        let brightnessInput = inputSource.getInputWithName(name: "Brightness")
        let brightnessInputDelay = inputSource.getInputWithName(name: "Brightness delay")

        let saturationInput = inputSource.getInputWithName(name: "Saturation")
        let saturationInputDelay = inputSource.getInputWithName(name: "Saturation delay")


        let statefulRotationX = floatFromInputs(inputs, name: "Stateful Rotation X")
        let statefulRotationY = floatFromInputs(inputs, name: "Stateful Rotation Y")
        let statefulRotationZ = floatFromInputs(inputs, name: "Stateful Rotation Z")

        let sceneStatefulRotationX = floatFromInputs(inputs, name: "Scene Stateful Rotation X")
        let sceneStatefulRotationY = floatFromInputs(inputs, name: "Scene Stateful Rotation Y")
        let sceneStatefulRotationZ = floatFromInputs(inputs, name: "Scene Stateful Rotation Z")

        let statefulColorShift = floatFromInputs(inputs, name: "Stateful Color Shift")



        func dimensionWaveContribution(amplitudeInput: SceneInput,
                                       frequencyInput: SceneInput,
                                       offsetInput: SceneInput,
                                       time: Float) -> Float {
            let amplitude = ensureValueIsFloat(amplitudeInput.getHistoryValue(millisecondsAgo: 0))
            if amplitude == 0.0 {
                return 0.0
            }
            let frequency = ensureValueIsFloat(frequencyInput.getHistoryValue(millisecondsAgo: 0))
            let phaseOffset = ensureValueIsFloat(offsetInput.getHistoryValue(millisecondsAgo: 0))
            let angle = Double((time * frequency) + phaseOffset) * 2.0 * Double.pi
            return amplitude * Float(sin(angle))
        }


        // The scene rotation is the same for every loop cube. It is applied per cube inside
        // the loop, so that the position can be added after it.
        let totalSceneRotationX = sceneRotationX + sceneStatefulRotationX
        let totalSceneRotationY = sceneRotationY + sceneStatefulRotationY
        let totalSceneRotationZ = sceneRotationZ + sceneStatefulRotationZ

        let sceneRotationMatrixX = matrix_rotation(angle: totalSceneRotationX, axis: SIMD3<Float>(1.0, 0.0, 0.0))
        let sceneRotationMatrixY = matrix_rotation(angle: totalSceneRotationY, axis: SIMD3<Float>(0.0, 1.0, 0.0))
        let sceneRotationMatrixZ = matrix_rotation(angle: totalSceneRotationZ, axis: SIMD3<Float>(0.0, 0.0, 1.0))

        let combinedSceneRotationMatrix = sceneRotationMatrixX * sceneRotationMatrixY * sceneRotationMatrixZ


        lines = []

        let cubeCounts: Int = outerLoopCubesCount
        let innerCubeCounts: Int = innerLoopCubesCount
        let totalCubesCount = max(cubeCounts * innerCubeCounts, 1)
        if cubeCounts > 0 && innerCubeCounts > 0 {
            for cubeCounter in 1...cubeCounts {
                let cubeOuterTime: Float = (cubeCounts > 1) ? Float(cubeCounter - 1) / Float(cubeCounts - 1) : 0.0
                for innerCubeCounter in 1...innerCubeCounts {
                    let cubeInnerTime: Float = (innerCubeCounts > 1) ? Float(innerCubeCounter - 1) / Float(innerCubeCounts - 1) : 0.0

                    let cubeTime = Float((cubeCounter + innerCubeCounter) - 1) / Float(totalCubesCount)

                    let facesOffsetDelayed = facesOffsetInput.getHistoryValue(millisecondsAgo:
                                                                                Double(floatFromInputs(inputs, name: "Face offset delay")) * Double(cubeTime) * 1000)

                    let innerCubesScalingValue = innerCubesScalingInput.getHistoryValue(millisecondsAgo:
                                                                                            Double(ensureValueIsFloat(innerCubesScalingDelay.getHistoryValue(millisecondsAgo: 0)) * cubeTime * 1000)
                    )
                    
                    let lineLengthDelayed = lineLengthInput.getHistoryValue(
                        millisecondsAgo: Double(lineLengthInputDelay.getHistoryValue(millisecondsAgo: 0) as! Float * cubeTime) * 1000
                    )
                    
                    let lineOffsetDelayed = lineOffsetInput.getHistoryValue(
                        millisecondsAgo: Double(lineOffsetInputDelay.getHistoryValue(millisecondsAgo: 0) as! Float * cubeTime) * 1000
                    )
                    
                    let lineGapDelayed = lineGapInput.getHistoryValue(
                        millisecondsAgo: Double(lineGapInputDelay.getHistoryValue(millisecondsAgo: 0) as! Float * cubeTime) * 1000
                    )

                    var cube = makeCube(
                        size:  1.0 + cubeTime * ensureValueIsFloat(innerCubesScalingValue),
                        offset: ensureValueIsFloat(facesOffsetDelayed),
                        lineLength: ensureValueIsFloat(lineLengthDelayed),
                        lineOffset: ensureValueIsFloat(lineOffsetDelayed),
                        lineGap: ensureValueIsFloat(lineGapDelayed)
                    )

                    let delayedRotationX = rotationXInput.getHistoryValue(millisecondsAgo: Double(rotationXInputDelay.getHistoryValue(millisecondsAgo: 0) as! Float * cubeTime) * 1000)
                    let delayedRotationY = rotationYInput.getHistoryValue(millisecondsAgo: Double(rotationYInputDelay.getHistoryValue(millisecondsAgo: 0) as! Float * cubeTime) * 1000)
                    let delayedRotationZ = rotationZInput.getHistoryValue(millisecondsAgo: Double(rotationZInputDelay.getHistoryValue(millisecondsAgo: 0) as! Float * cubeTime) * 1000)

                    let rotationXOffset = ensureValueIsFloat(rotationXOffsetInput.getHistoryValue(millisecondsAgo: Double(rotationXOffsetInputDelay.getHistoryValue(millisecondsAgo: 0) as! Float * cubeTime) * 1000)) * cubeTime
                    let rotationYOffset = ensureValueIsFloat(rotationYOffsetInput.getHistoryValue(millisecondsAgo: Double(rotationYOffsetInputDelay.getHistoryValue(millisecondsAgo: 0) as! Float * cubeTime) * 1000)) * cubeTime
                    let rotationZOffset = ensureValueIsFloat(rotationZOffsetInput.getHistoryValue(millisecondsAgo: Double(rotationZOffsetInputDelay.getHistoryValue(millisecondsAgo: 0) as! Float * cubeTime) * 1000)) * cubeTime


                    let lineWidthDelayFloat: Float = ensureValueIsFloat(lineWidthInputDelay.getHistoryValue(millisecondsAgo: 0))
                    let delayedLineWidth = lineWidthInput.getHistoryValue(millisecondsAgo: Double(lineWidthDelayFloat) * Double(cubeTime) * 1000)

                    let delayedWidthDelay = widthInputDelay.getHistoryValue(millisecondsAgo: 0)
                    let widthDelayFloat: Float = ensureValueIsFloat(delayedWidthDelay)
                    let delayedWidth = widthInput.getHistoryValue(millisecondsAgo: Double(widthDelayFloat) * Double(cubeTime) * 1000)

                    let heightDelay = heightInputDelay.getHistoryValue(millisecondsAgo: 0)
                    let heightDelayFloat: Float = ensureValueIsFloat(heightDelay)
                    let delayedHeight = heightInput.getHistoryValue(millisecondsAgo: Double(heightDelayFloat) * Double(cubeTime) * 1000)

                    let depthDelay = depthInputDelay.getHistoryValue(millisecondsAgo: 0)
                    let depthDelayFloat: Float = ensureValueIsFloat(depthDelay)
                    let delayedDepth = depthInput.getHistoryValue(millisecondsAgo: Double(depthDelayFloat) * Double(cubeTime) * 1000)

                    // Enforce delayed rotation to be a float
                    let delayedRotationXFloat: Float = ensureValueIsFloat(delayedRotationX)
                    let delayedRotationYFloat: Float = ensureValueIsFloat(delayedRotationY)
                    let delayedRotationZFloat: Float = ensureValueIsFloat(delayedRotationZ)




                    let delayedLineWidthFloat: Float = ensureValueIsFloat(delayedLineWidth)



                    for i in 0..<cube.count {
                        cube[i].lineWidthStart = delayedLineWidthFloat
                        cube[i].lineWidthEnd = delayedLineWidthFloat
                    }

                    // Apply width, height, depth transforms
                    let baseWidthScale = ensureValueIsFloat(delayedWidth)
                    let baseHeightScale = ensureValueIsFloat(delayedHeight)
                    let baseDepthScale = ensureValueIsFloat(delayedDepth)

                    let widthOuterWave = dimensionWaveContribution(amplitudeInput: waveAmlitudeOuterLoopWidth,
                                                                   frequencyInput: waveFrequencyOuterLoopWidth,
                                                                   offsetInput: waveOffsetOuterLoopWidth,
                                                                   time: cubeOuterTime)
                    let widthInnerWave = dimensionWaveContribution(amplitudeInput: waveAmlitudeInnerLoopWidth,
                                                                   frequencyInput: waveFrequencyInnerLoopWidth,
                                                                   offsetInput: waveOffsetInnerLoopWidth,
                                                                   time: cubeInnerTime)
                    let finalWidthScale = baseWidthScale + widthOuterWave + widthInnerWave

                    let heightOuterWave = dimensionWaveContribution(amplitudeInput: waveAmplitudeOuterLoopHeight,
                                                                    frequencyInput: waveFrequencyOuterLoopHeight,
                                                                    offsetInput: waveOffsetOuterLoopHeight,
                                                                    time: cubeOuterTime)
                    let heightInnerWave = dimensionWaveContribution(amplitudeInput: waveAmplitudeInnerLoopHeight,
                                                                    frequencyInput: waveFrequencyInnerLoopHeight,
                                                                    offsetInput: waveOffsetInnerLoopHeight,
                                                                    time: cubeInnerTime)
                    let finalHeightScale = baseHeightScale + heightOuterWave + heightInnerWave

                    let depthOuterWave = dimensionWaveContribution(amplitudeInput: waveAmplitudeOuterLoopDepth,
                                                                   frequencyInput: waveFrequencyOuterLoopDepth,
                                                                   offsetInput: waveOffsetOuterLoopDepth,
                                                                   time: cubeOuterTime)
                    let depthInnerWave = dimensionWaveContribution(amplitudeInput: waveAmplitudeInnerLoopDepth,
                                                                   frequencyInput: waveFrequencyInnerLoopDepth,
                                                                   offsetInput: waveOffsetInnerLoopDepth,
                                                                   time: cubeInnerTime)
                    let finalDepthScale = baseDepthScale + depthOuterWave + depthInnerWave

                    for i in 0..<cube.count {
                        cube[i].startPoint.y *= finalHeightScale
                        cube[i].endPoint.y *= finalHeightScale

                        cube[i].startPoint.x *= finalWidthScale
                        cube[i].endPoint.x *= finalWidthScale

                        cube[i].startPoint.z *= finalDepthScale
                        cube[i].endPoint.z *= finalDepthScale
                    }

                    // Apply size and rotation
                    for i in 0..<cube.count {
                        cube[i].startPoint *= size
                        cube[i].endPoint *= size
                    }
                    let rotationMatrixX = matrix_rotation(angle: delayedRotationXFloat + statefulRotationX + rotationXOffset, axis: SIMD3<Float>(x: 1, y: 0, z: 0))
                    let rotationMatrixY = matrix_rotation(angle: delayedRotationYFloat + statefulRotationY + rotationYOffset, axis: SIMD3<Float>(x: 0, y: 1, z: 0))
                    let rotationMatrixZ = matrix_rotation(angle: delayedRotationZFloat + statefulRotationZ + rotationZOffset, axis: SIMD3<Float>(x: 0, y: 0, z: 1))

                    let combinedRotationMatrix = rotationMatrixZ * rotationMatrixY * rotationMatrixX

                    //                for i in 0..<cube.count {
                    //                    cube[i] = cube[i].applyMatrix(rotationMatrixX)
                    //                }
                    //
                    //                for i in 0..<cube.count {
                    //                    cube[i] = cube[i].applyMatrix(rotationMatrixY)
                    //                }
                    //
                    //                for i in 0..<cube.count {
                    //                    cube[i] = cube[i].applyMatrix(rotationMatrixZ)
                    //                }
                    // Rotate around the rotation origin: p' = R * (p - origin) + origin.
                    for i in 0..<cube.count {
                        cube[i].startPoint -= rotationOrigin
                        cube[i].endPoint -= rotationOrigin
                        cube[i] = cube[i].applyMatrix(combinedRotationMatrix)
                        cube[i].startPoint += rotationOrigin
                        cube[i].endPoint += rotationOrigin
                    }


                    let scalingMatrix = matrix_scale(scale: SIMD3<Float>(repeating: 1.0))

                    var xTranslateOuterLoop: Float = 0.0
                    if cubeCounts > 1 {
                        xTranslateOuterLoop = (cubeOuterTime - 0.5)
                    }
                    var xTranslateInnerLoop: Float = 0.0
                    if innerCubeCounts > 1 {
                        xTranslateInnerLoop = (cubeInnerTime - 0.5)
                    }

                    var yTranslateOuterLoop: Float = 0.0
                    if cubeCounts > 1 {
                        yTranslateOuterLoop = (cubeOuterTime - 0.5)
                    }
                    var yTranslateInnerLoop: Float = 0.0
                    if innerCubeCounts > 1 {
                        yTranslateInnerLoop = (cubeInnerTime - 0.5)
                    }

                    var zTranslateOuterLoop: Float = 0.0
                    if cubeCounts > 1 {
                        zTranslateOuterLoop = (cubeOuterTime - 0.5)
                    }
                    var zTranslateInnerLoop: Float = 0.0
                    if innerCubeCounts > 1 {
                        zTranslateInnerLoop = (cubeInnerTime - 0.5)
                    }


                    let outerLoopXTranslate = outerLoopCubesSpreadXInput.getHistoryValue(
                        millisecondsAgo: Double(ensureValueIsFloat(
                            outerLoopCubesSpreadXInputDelay.getHistoryValue(millisecondsAgo: 0))
                                                * cubeOuterTime * 1000
                        )
                    )
                    let innerLoopXTranslate = innerLoopCubesSpreadXInput.getHistoryValue(
                        millisecondsAgo: Double(ensureValueIsFloat(
                            innerLoopCubesSpreadXInputDelay.getHistoryValue(millisecondsAgo: 0))
                                                * cubeInnerTime * 1000
                        )
                    )

                    let outerLoopYTranslate = outerLoopCubesSpreadYInput.getHistoryValue(
                        millisecondsAgo: Double(ensureValueIsFloat(
                            outerLoopCubesSpreadYInputDelay.getHistoryValue(millisecondsAgo: 0))
                                                * cubeOuterTime * 1000
                        )
                    )
                    let innerLoopYTranslate = innerLoopCubesSpreadYInput.getHistoryValue(
                        millisecondsAgo: Double(ensureValueIsFloat(
                            innerLoopCubesSpreadYInputDelay.getHistoryValue(millisecondsAgo: 0))
                                                * cubeInnerTime * 1000
                        )
                    )

                    let outerLoopZTranslate = outerLoopCubesSpreadZInput.getHistoryValue(
                        millisecondsAgo: Double(ensureValueIsFloat(
                            outerLoopCubesSpreadZInputDelay.getHistoryValue(millisecondsAgo: 0))
                                                * cubeOuterTime * 1000
                        )
                    )
                    let innerLoopZTranslate = innerLoopCubesSpreadZInput.getHistoryValue(
                        millisecondsAgo: Double(ensureValueIsFloat(
                            innerLoopCubesSpreadZInputDelay.getHistoryValue(millisecondsAgo: 0))
                                                * cubeInnerTime * 1000
                        )
                    )

                    let translateXOuterWave = dimensionWaveContribution(
                        amplitudeInput: waveAmplituteOuterLoopTranslateXInput,
                        frequencyInput: waveFrequencyOuterLoopTranslateXInput,
                        offsetInput: waveOffsetOuterLoopTranslateXInput,
                        time: cubeOuterTime
                    )
                    let translateXInnerWave = dimensionWaveContribution(
                        amplitudeInput: waveAmplituteInnerLoopTranslateXInput,
                        frequencyInput: waveFrequencyInnerLoopTranslateXInput,
                        offsetInput: waveOffsetInnerLoopTranslateXInput,
                        time: cubeInnerTime
                    )

                    let translateYOuterWave = dimensionWaveContribution(
                        amplitudeInput: waveAmplituteOuterLoopTranslateYInput,
                        frequencyInput: waveFrequencyOuterLoopTranslateYInput,
                        offsetInput: waveOffsetOuterLoopTranslateYInput,
                        time: cubeOuterTime
                    )
                    let translateYInnerWave = dimensionWaveContribution(
                        amplitudeInput: waveAmplituteInnerLoopTranslateYInput,
                        frequencyInput: waveFrequencyInnerLoopTranslateYInput,
                        offsetInput: waveOffsetInnerLoopTranslateYInput,
                        time: cubeInnerTime
                    )

                    let translateZOuterWave = dimensionWaveContribution(
                        amplitudeInput: waveAmplituteOuterLoopTranslateZInput,
                        frequencyInput: waveFrequencyOuterLoopTranslateZInput,
                        offsetInput: waveOffsetOuterLoopTranslateZInput,
                        time: cubeOuterTime
                    )

                    let translateZInnerWave = dimensionWaveContribution(
                        amplitudeInput: waveAmplituteInnerLoopTranslateZInput,
                        frequencyInput: waveFrequencyInnerLoopTranslateZInput,
                        offsetInput: waveOffsetInnerLoopTranslateZInput,
                        time: cubeInnerTime
                    )

                    let translateX = (xTranslateOuterLoop * ensureValueIsFloat(outerLoopXTranslate)) +
                    (xTranslateInnerLoop * ensureValueIsFloat(innerLoopXTranslate)) +
                    translateXOuterWave + translateXInnerWave

                    let translateY = (yTranslateOuterLoop * ensureValueIsFloat(outerLoopYTranslate)) +
                    (yTranslateInnerLoop * ensureValueIsFloat(innerLoopYTranslate)) +
                    translateYOuterWave + translateYInnerWave

                    let translateZ = (zTranslateOuterLoop * ensureValueIsFloat(outerLoopZTranslate)) +
                    (zTranslateInnerLoop * ensureValueIsFloat(innerLoopZTranslate)) +
                    translateZOuterWave + translateZInnerWave

                    var matrixTranslate = matrix_translation(translation: SIMD3<Float>(translateX,
                                                                                       translateY,
                                                                                       translateZ))


                    let combinedMatrix = matrixTranslate * scalingMatrix



                    let colorTime = (Double(cubeTime) + Double(statefulColorShift)).truncatingRemainder(dividingBy: 1.00001)

                    let brightnessDelayValue = ensureValueIsFloat(
                        brightnessInputDelay.getHistoryValue(millisecondsAgo: 0)
                    )
                    let brightnessValue = brightnessInput.getHistoryValue(
                        millisecondsAgo: Double(brightnessDelayValue * cubeTime * 1000)
                    )

                    let saturationDelayValue = ensureValueIsFloat(
                        saturationInputDelay.getHistoryValue(millisecondsAgo: 0)
                    )
                    let saturationValue = saturationInput.getHistoryValue(
                        millisecondsAgo: Double(saturationDelayValue * cubeTime * 1000)
                    )

                    let brightnessFloat = ensureValueIsFloat(brightnessValue)
                    let saturationFloat = ensureValueIsFloat(saturationValue)

                    // Camera-distance colouring of this cube: the near and far colours get the
                    // cube's brightness and saturation (the same HSL adjustment as the cube
                    // colour, keeping their alpha), and the distance settings their delays.
                    var cubeDistanceColoring: LineDistanceColoring?
                    if lineColorMode == .cameraDistance {
                        func adjusted(_ color: SIMD4<Float>) -> SIMD4<Float> {
                            let base = Color(red: Double(color.x), green: Double(color.y), blue: Double(color.z))
                            let rgb = ColorScale(colors: [base, base], mode: .rgb).color(
                                at: 0,
                                saturation: Double(saturationFloat),
                                brightness: Double(brightnessFloat)
                            ).toSIMD4()
                            return SIMD4<Float>(rgb.x, rgb.y, rgb.z, color.w)
                        }
                        cubeDistanceColoring = LineDistanceColoring(
                            nearColor: adjusted(nearColor),
                            farColor: adjusted(farColor),
                            farDistance: delayedValue(farDistanceInput, delay: farDistanceInputDelay, cubeTime: cubeTime),
                            steepness: delayedValue(distanceSteepnessInput, delay: distanceSteepnessInputDelay, cubeTime: cubeTime),
                            offset: delayedValue(distanceOffsetInput, delay: distanceOffsetInputDelay, cubeTime: cubeTime)
                        )
                    }

                    for i in 0..<cube.count {
                        cube[i] = cube[i].applyMatrix(combinedMatrix)
                        cube[i].lineWidthStart = delayedLineWidthFloat
                        cube[i].lineWidthEnd = delayedLineWidthFloat

                        //                secondCube[i] = secondCube[i].setBasicEndPointColors(
                        //                    startColor: colorScale.color(at: Double(cubeTime)).toSIMD4(),
                        //                    endColor: colorScale.color(at: Double(cubeTime)).toSIMD4()
                        //                )

                        let finalColor: SIMD4<Float>
                        if isRGBColorMode {
                            let redStartDelayValue = ensureValueIsFloat(
                                redStartDelayInput.getHistoryValue(millisecondsAgo: 0)
                            )
                            let redStartValue = redStartInput.getHistoryValue(
                                millisecondsAgo: Double(redStartDelayValue * cubeTime * 1000)
                            )
                            let redStartFloat = min(max(ensureValueIsFloat(redStartValue), 0.0), 1.0)

                            let greenStartDelayValue = ensureValueIsFloat(
                                greenStartDelayInput.getHistoryValue(millisecondsAgo: 0)
                            )
                            let greenStartValue = greenStartInput.getHistoryValue(
                                millisecondsAgo: Double(greenStartDelayValue * cubeTime * 1000)
                            )
                            let greenStartFloat = min(max(ensureValueIsFloat(greenStartValue), 0.0), 1.0)

                            let blueStartDelayValue = ensureValueIsFloat(
                                blueStartDelayInput.getHistoryValue(millisecondsAgo: 0)
                            )
                            let blueStartValue = blueStartInput.getHistoryValue(
                                millisecondsAgo: Double(blueStartDelayValue * cubeTime * 1000)
                            )
                            let blueStartFloat = min(max(ensureValueIsFloat(blueStartValue), 0.0), 1.0)

                            let redEndDelayValue = ensureValueIsFloat(
                                redEndDelayInput.getHistoryValue(millisecondsAgo: 0)
                            )
                            let redEndValue = redEndInput.getHistoryValue(
                                millisecondsAgo: Double(redEndDelayValue * cubeTime * 1000)
                            )
                            let redEndFloat = min(max(ensureValueIsFloat(redEndValue), 0.0), 1.0)

                            let greenEndDelayValue = ensureValueIsFloat(
                                greenEndDelayInput.getHistoryValue(millisecondsAgo: 0)
                            )
                            let greenEndValue = greenEndInput.getHistoryValue(
                                millisecondsAgo: Double(greenEndDelayValue * cubeTime * 1000)
                            )
                            let greenEndFloat = min(max(ensureValueIsFloat(greenEndValue), 0.0), 1.0)

                            let blueEndDelayValue = ensureValueIsFloat(
                                blueEndDelayInput.getHistoryValue(millisecondsAgo: 0)
                            )
                            let blueEndValue = blueEndInput.getHistoryValue(
                                millisecondsAgo: Double(blueEndDelayValue * cubeTime * 1000)
                            )
                            let blueEndFloat = min(max(ensureValueIsFloat(blueEndValue), 0.0), 1.0)

                            let rgbStartColor = Color(
                                red: Double(redStartFloat),
                                green: Double(greenStartFloat),
                                blue: Double(blueStartFloat)
                            )

                            let rgbEndColor = Color(
                                red: Double(redEndFloat),
                                green: Double(greenEndFloat),
                                blue: Double(blueEndFloat)
                            )

                            let rgbScale = ColorScale(colors: [rgbStartColor, rgbEndColor], mode: .rgb)
                            finalColor = rgbScale.color(
                                at: Double(colorTime),
                                saturation: Double(saturationFloat),
                                brightness: Double(brightnessFloat)
                            ).toSIMD4()
                        } else {
                            finalColor = colorScale.color(
                                at: Double(colorTime),
                                saturation: Double(saturationFloat),
                                brightness: Double(brightnessFloat)
                            ).toSIMD4()
                        }

                        cube[i] = cube[i].setBasicEndPointColors(
                            startColor: finalColor,
                            endColor: finalColor
                        )
                        if let cubeDistanceColoring {
                            cube[i] = cube[i].setCameraDistanceColors(cubeDistanceColoring)
                        }
                        cube[i] = cube[i].setLineCaps(lineCap)
                    }

                    // Scene rotation first, then the position, so the construct turns in place
                    // wherever it is positioned. The position is delayed per loop cube.
                    let position = SIMD3<Float>(
                        ensureValueIsFloat(positionXInput.getHistoryValue(millisecondsAgo: Double(positionXDelay * cubeTime) * 1000)),
                        ensureValueIsFloat(positionYInput.getHistoryValue(millisecondsAgo: Double(positionYDelay * cubeTime) * 1000)),
                        ensureValueIsFloat(positionZInput.getHistoryValue(millisecondsAgo: Double(positionZDelay * cubeTime) * 1000))
                    )
                    for i in 0..<cube.count {
                        cube[i] = cube[i].applyMatrix(combinedSceneRotationMatrix)
                        cube[i].startPoint += position
                        cube[i].endPoint += position
                    }

                    lines += cube
                }
            }
        }

        return lines
    }
}

func makeCube(size: Float = 1.0, offset: Float = 0.0, lineLength: Float = 1.0, lineOffset: Float = 0.0, lineGap: Float = 0.0) -> [Line] {
    let scale = max(0, lineLength)
    let gap = min(max(lineGap, 0), 1)
 
    // Turns one full cube edge (corner to corner) into zero, one or two visible lines.
    func segments(from a: SIMD3<Float>, to b: SIMD3<Float>) -> [Line] {
        let delta = b - a
        let length = simd_length(delta)
        guard length > 0, scale > 0, gap < 1 else { return [] }
        let dir = delta / length
 
        // Scale about the midpoint, then slide along the line's own direction.
        let mid = (a + b) * 0.5 + dir * lineOffset
        let half = length * 0.5 * scale
        let start = mid - dir * half
        let end = mid + dir * half
 
        if gap == 0 {
            return [Line(startPoint: start, endPoint: end)]
        }
 
        // Outer ends stay where they are; only the middle opens up.
        let gapHalf = half * gap
        return [
            Line(startPoint: start, endPoint: mid - dir * gapHalf),
            Line(startPoint: mid + dir * gapHalf, endPoint: end)
        ]
    }
 
    let signs: [(Float, Float)] = [(-1, -1), (1, -1), (1, 1), (-1, 1)]
 
    // Outline of the face perpendicular to axis `n`, at coordinate `d` on that axis.
    // `u` and `v` are the two in-plane axes (0 = x, 1 = y, 2 = z).
    func facePerimeter(normal n: Int, u: Int, v: Int, at d: Float) -> [Line] {
        let corners = signs.map { s -> SIMD3<Float> in
            var p = SIMD3<Float>(repeating: 0)
            p[n] = d
            p[u] = s.0 * size
            p[v] = s.1 * size
            return p
        }
        return (0..<4).flatMap { segments(from: corners[$0], to: corners[($0 + 1) % 4]) }
    }
 
    let d = size + offset
    var lines: [Line] = []
 
    // Front and back faces (z)
    lines += facePerimeter(normal: 2, u: 0, v: 1, at: -d)
    lines += facePerimeter(normal: 2, u: 0, v: 1, at: d)
 
    if offset == 0 {
        // Regular cube: the four edges connecting front to back complete the 12 edges.
        for s in signs {
            lines += segments(from: SIMD3<Float>(s.0 * size, s.1 * size, -size),
                              to: SIMD3<Float>(s.0 * size, s.1 * size, size))
        }
    } else {
        // Exploded cube: every face gets its own outline.
        lines += facePerimeter(normal: 0, u: 1, v: 2, at: -d) // left
        lines += facePerimeter(normal: 0, u: 1, v: 2, at: d)  // right
        lines += facePerimeter(normal: 1, u: 0, v: 2, at: -d) // bottom
        lines += facePerimeter(normal: 1, u: 0, v: 2, at: d)  // top
    }
 
    return lines
}

