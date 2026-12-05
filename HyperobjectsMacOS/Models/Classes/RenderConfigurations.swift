//
//  RenderConfigurations.swift
//  HyperobjectsMacOS
//
//  Created by Erwin Hoogerwoord on 08/02/2025.
//

import Foundation
import SwiftUI

enum GeometryTriggerMode: Equatable {
    case onRenderRequest        // existing: render thread drives the queue
    case fixedClock(hz: Double) // independent DispatchSourceTimer on the geometry queue
    case onInputChange          // only when refreshSceneInputSnapshot is called
}

/// Where the live-code overlay is drawn.
enum CodeOverlayOutput: String, CaseIterable, Identifiable {
    /// SwiftUI layer on top of the MTKView: visible in the window (and on a projector
    /// showing the window), NOT in Syphon.
    case screen = "Screen only"
    /// Rasterized and composited into the Metal frame before the Syphon publish.
    case burnedIn = "Burned into frame (Syphon)"
    var id: String { rawValue }
}

class RenderConfigurations: ObservableObject {
    /// Camera/projection overrides from the running script (not @Published: read per frame
    /// by the renderer, not by views).
    let scriptRenderOverrides = ScriptRenderOverrides()

    @Published var pipeline: String = "default"

    @Published var geometryTriggerMode: GeometryTriggerMode = .onRenderRequest
    
    @Published var renderBoundingBoxes: Bool = false
    
    @Published var freeCameraControl: Bool = false
    
    @Published var renderPoints: Bool = false
    
    @Published var renderSDFLines: Bool = true
    
    @Published var renderLinesOverlay: Bool = false
    
    @Published var showOverlay: Bool = true

    @Published var showSquareBounds: Bool = false

    // MARK: Render resolution (applies to every render view, and so to the Syphon output)
    /// `.dynamic` renders at the view's pixel size; `.fixed` at `renderPixelWidth` x `renderPixelHeight`,
    /// scaled into the view with the aspect ratio kept.
    @Published var resolutionMode: ResolutionMode = .dynamic
    @Published var renderPixelWidth: Int = 2048
    @Published var renderPixelHeight: Int = 2048
    /// Fixed mode only: size the render windows so one render pixel is one display pixel.
    @Published var lockWindowToResolution: Bool = false
    @Published var renderScalingFilter: RenderScalingFilter = .smooth
    /// Per render window ("Main", "Secondary"): how the render is currently displayed.
    @Published var resolutionStatus: [String: String] = [:]

    /// The fixed drawable size, or nil when rendering at the view's size.
    var fixedRenderPixelSize: CGSize? {
        guard resolutionMode == .fixed else { return nil }
        return CGSize(width: RenderResolution.clampPixels(renderPixelWidth),
                      height: RenderResolution.clampPixels(renderPixelHeight))
    }

    /// Small white plot in the top right corner of a render view: the audio envelope curve
    /// with the live input -> output level. Screen only, not part of the Syphon output or
    /// recordings. One toggle per render window: this one is the main window.
    @Published var showAudioEnvelopePreview: Bool = false
    /// The same preview in the secondary render window.
    @Published var showAudioEnvelopePreviewInSecondaryWindow: Bool = false

    // MARK: Live code overlay (not per-scene overridable: these are performance settings)
    @Published var showCodeOverlay: Bool = false
    @Published var codeOverlayOutput: CodeOverlayOutput = .screen
    /// Cmd+Return evaluates the buffer and then writes it to the attached file.
    @Published var codeEvaluateAlsoSaves: Bool = false
    /// Line-number gutter next to the code.
    @Published var showCodeLineNumbers: Bool = false
    /// Last `console.log` lines under the code.
    @Published var showCodeConsole: Bool = false
    /// Live readout of selected inputState values.
    @Published var showCodeInputReadout: Bool = false
    /// Comma-separated inputState keys for the readout; dotted paths reach into objects (midi.knobs).
    @Published var codeInputReadoutKeys: String = "time, audioAmplitude"
    /// Which script the code overlay edits: the JS script or the post-process shader (⌥⌘L).
    @Published var activeCodeTarget: LiveCodeTarget = .javascript
    /// Both render windows show the same code with one shared caret. Each can be editable or
    /// read-only (shows the caret and follows the scrolling, takes no input).
    @Published var codeEditableInMainWindow: Bool = true
    @Published var codeEditableInSecondaryWindow: Bool = true

    func isCodeEditable(in window: CodeOverlayRole) -> Bool {
        switch window {
        case .main: return codeEditableInMainWindow
        case .secondary: return codeEditableInSecondaryWindow
        case .none: return false
        }
    }

    // MARK: Post-process shader
    /// Off: the loaded shader is skipped (bypass) without unloading it.
    @Published var postProcessEnabled: Bool = true
    /// Every for/while loop in the shader stops after this many iterations.
    @Published var postProcessLoopLimit: Int = PostProcessShaderSource.defaultLoopLimit

    @Published var runScriptOnFrameChange: Bool = false
    
    @Published var showAudioControls: Bool = false
    
    @Published var cameraDistance: Float = 1.7320508075688772
    
    @Published var previousColorVisibility: Float = 0.0
    
    @Published var binVisibility: Float = 0.0
    
    @Published var binGridVisibility: Float = 0.0
    
    @Published var boundingBoxVisibility: Float = 0.0
    
    @Published var lineColorStrength: Float = 1.0
    
    @Published var lineTimeDebugGradientStrength: Float = 0.0
    
    @Published var blendRadius: Float = 0.0;

    @Published var blendIntensity: Float = 0.0;

    // Chromatic Aberration
    @Published var chromaticAberrationEnabled: Bool = false
    @Published var chromaticAberrationIntensity: Float = 0.5
    @Published var chromaticAberrationRedOffset: Float = -2.0
    @Published var chromaticAberrationGreenOffset: Float = 0.0
    @Published var chromaticAberrationBlueOffset: Float = 2.0
    @Published var chromaticAberrationRadialPower: Float = 2.0
    @Published var chromaticAberrationUseRadialMode: Bool = true
    @Published var chromaticAberrationAngle: Float = 0.0  // Radians, for uniform mode
    @Published var chromaticAberrationUseSpectralMode: Bool = true  // Physically-based spectral dispersion
    @Published var chromaticAberrationDispersionStrength: Float = 5.0  // Pixels at 400nm
    @Published var chromaticAberrationReferenceWavelength: Float = 550.0  // nm, no shift at this wavelength
    
    @Published var lineTimeDebugStartGradientColor: ColorInput = ColorInput(initialColor: Color.init(red: 1.0, green: 0.0, blue: 1.0))
    @Published var lineTimeDebugEndGradientColor: ColorInput = ColorInput(initialColor: Color.init(red: 0.0, green: 1.0, blue: 0.0))
    
    @Published var binDepth: Int = 16
    
    @Published var projectionMix: Float = 1.0
    
    @Published var FOVDivision: Float = 3.0
    
    @Published var orthographicProjectionHeight: Float = 2.0
    
    @Published var backgroundColor: ColorInput = ColorInput(initialColor: .black)

    @Published var bandFieldDisplacementEnabled: Bool = true
    @Published var bandFieldExtraBinOverlapPx: Float = 0.0
    @Published var bandFieldForceRenderEveryFrame: Bool = false


}

enum BandFieldPreviewMode: String, CaseIterable, Identifiable {
    case rawRGB = "Raw RGB"
    case displacement = "Displacement"

    var id: String { rawValue }
}

struct BandFieldBand: Equatable {
    var center: Float
    var halfWidth: Float
    var featherW: Float
    var featherWMode: UInt32
    var centerL: Float
    var halfLength: Float
    var featherL: Float
    var featherLMode: UInt32
    var alpha: Float
    var colorStart: SIMD4<Float>
    var colorEnd: SIMD4<Float>
    var gradMode: UInt32
    var dispersionPx: Float
    var rainbowBrightness: Float
}

struct BandFieldLayer: Equatable {
    var axis: UInt32
    var blendMode: UInt32
    var opacity: Float
    var bands: [BandFieldBand]
}

struct BandFieldState: Equatable {
    var enabled: Bool = false
    var xAmplitudePx: Float = 0
    var yAmplitudePx: Float = 0
    var layers: [BandFieldLayer] = []

    var maxOffsetPx: Float {
        guard enabled else { return 0 }
        let maxDispersion = layers.reduce(Float(0)) { layerMax, layer in
            max(layerMax, layer.bands.reduce(Float(0)) { bandMax, band in
                max(bandMax, abs(band.dispersionPx))
            })
        }
        return max(abs(xAmplitudePx), abs(yAmplitudePx)) + maxDispersion
    }
}

struct ShaderBandFieldBand {
    var center: Float
    var halfWidth: Float
    var featherW: Float
    var centerL: Float
    var halfLength: Float
    var featherL: Float
    var alpha: Float
    var colorStart: SIMD4<Float>
    var colorEnd: SIMD4<Float>
    var axis: UInt32
    var gradMode: UInt32
    var dispersionPx: Float = 0
    var rainbowBrightness: Float = 1
    var featherWMode: UInt32 = 0
    var featherLMode: UInt32 = 0
}

struct BandFieldUniforms {
    var bandCount: UInt32 = 0
    var enabled: UInt32 = 0
    var xAmplitudePx: Float = 0
    var yAmplitudePx: Float = 0
    var previewMode: UInt32 = 0
    var _padding0: UInt32 = 0
    var _padding1: UInt32 = 0
    var _padding2: UInt32 = 0
}

final class BandFieldManager: ObservableObject {
    private(set) var state = BandFieldState()
    @Published var previewMode: BandFieldPreviewMode = .rawRGB
    private(set) var warningMessage: String?

    let maxBands = 256
    private let lock = NSLock()
    private var version: UInt64 = 0
    private var cachedShaderBands: [ShaderBandFieldBand] = []
    private var cachedUniforms = BandFieldUniforms()

    func apply(_ value: StateValue) {
        do {
            let nextState = try Self.parse(value, maxBands: maxBands)
            let nextBands = Self.makeShaderBands(from: nextState, maxBands: maxBands)
            let nextUniforms = Self.makeUniforms(from: nextState, bandCount: nextBands.count, previewMode: .rawRGB)
            lock.lock()
            if nextState == state {
                warningMessage = nil
                lock.unlock()
                return
            }
            version &+= 1
            cachedShaderBands = nextBands
            cachedUniforms = nextUniforms
            state = nextState
            warningMessage = nil
            lock.unlock()
        } catch {
            setDisabledState(warning: "Invalid bands output: \(error)")
        }
    }

    func disable() {
        setDisabledState(warning: nil)
    }

    private func setDisabledState(warning: String?) {
        let disabled = BandFieldState()
        lock.lock()
        if state == disabled {
            warningMessage = warning
            lock.unlock()
            return
        }
        version &+= 1
        cachedShaderBands = []
        cachedUniforms = BandFieldUniforms()
        state = disabled
        warningMessage = warning
        lock.unlock()
    }

    func snapshot() -> (version: UInt64, bands: [ShaderBandFieldBand], uniforms: BandFieldUniforms, state: BandFieldState, warningMessage: String?) {
        lock.lock()
        let result = (version, cachedShaderBands, cachedUniforms, state, warningMessage)
        lock.unlock()
        return result
    }

    func shaderBands() -> [ShaderBandFieldBand] {
        Self.makeShaderBands(from: state, maxBands: maxBands)
    }

    private static func makeShaderBands(from state: BandFieldState, maxBands: Int) -> [ShaderBandFieldBand] {
        var output: [ShaderBandFieldBand] = []
        output.reserveCapacity(min(maxBands, state.layers.reduce(0) { $0 + $1.bands.count }))
        for layer in state.layers {
            for band in layer.bands {
                guard output.count < maxBands else { return output }
                output.append(ShaderBandFieldBand(
                    center: band.center,
                    halfWidth: band.halfWidth,
                    featherW: band.featherW,
                    centerL: band.centerL,
                    halfLength: band.halfLength,
                    featherL: band.featherL,
                    alpha: band.alpha * layer.opacity,
                    colorStart: band.colorStart,
                    colorEnd: band.colorEnd,
                    axis: layer.axis,
                    gradMode: band.gradMode,
                    dispersionPx: band.dispersionPx,
                    rainbowBrightness: band.rainbowBrightness,
                    featherWMode: band.featherWMode,
                    featherLMode: band.featherLMode
                ))
            }
        }
        return output
    }

    func uniforms(previewMode: BandFieldPreviewMode? = nil) -> BandFieldUniforms {
        let mode = previewMode ?? self.previewMode
        let current = snapshot()
        return Self.makeUniforms(from: current.state, bandCount: current.bands.count, previewMode: mode)
    }

    private static func makeUniforms(from state: BandFieldState, bandCount: Int, previewMode: BandFieldPreviewMode) -> BandFieldUniforms {
        return BandFieldUniforms(
            bandCount: UInt32(bandCount),
            enabled: state.enabled ? 1 : 0,
            xAmplitudePx: state.xAmplitudePx,
            yAmplitudePx: state.yAmplitudePx,
            previewMode: previewMode == .rawRGB ? 0 : 1
        )
    }

    func samplePreviewColor(x: Double, y: Double, mode: BandFieldPreviewMode) -> Color {
        Self.samplePreviewColor(state: snapshot().state, x: x, y: y, mode: mode)
    }

    static func samplePreviewColor(state: BandFieldState, x: Double, y: Double, mode: BandFieldPreviewMode) -> Color {
        guard state.enabled else { return Color.black.opacity(0.2) }
        let ndc = SIMD2<Float>(Float(x) * 2 - 1, 1 - Float(y) * 2)
        var premul = SIMD4<Float>(0.5, 0.5, 0, 0)
        for layer in state.layers {
            var layerColor = SIMD4<Float>(0, 0, 0, 0)
            for band in layer.bands {
                let c = Self.evaluate(band, layerAxis: layer.axis, ndc: ndc)
                layerColor = c + layerColor * (1 - c.w)
            }
            layerColor *= layer.opacity
            premul = layerColor + premul * (1 - layerColor.w)
        }
        if mode == .displacement {
            let dx = (premul.x - 0.5) * state.xAmplitudePx
            let dy = (premul.y - 0.5) * state.yAmplitudePx
            let scale = max(state.maxOffsetPx, 1)
            return Color(red: Double(0.5 + dx / (2 * scale)), green: Double(0.5 + dy / (2 * scale)), blue: Double(premul.z))
        }
        return Color(red: Double(min(max(premul.x, 0), 1)), green: Double(min(max(premul.y, 0), 1)), blue: Double(min(max(premul.z, 0), 1)), opacity: 1)
    }

    private static func evaluate(_ band: BandFieldBand, layerAxis: UInt32, ndc: SIMD2<Float>) -> SIMD4<Float> {
        let vertical = layerAxis == 0
        let across = vertical ? ndc.x : ndc.y
        let along = vertical ? ndc.y : ndc.x
        let covA = boxCoverage(across, center: band.center, half: band.halfWidth, aa: band.featherW, mode: band.featherWMode)
        let covL = boxCoverage(along, center: band.centerL, half: band.halfLength, aa: band.featherL, mode: band.featherLMode)
        let cov = covA * covL
        guard cov > 0 else { return SIMD4<Float>(0, 0, 0, 0) }
        let t: Float
        if band.gradMode == 0 {
            t = min(max((across - (band.center - band.halfWidth)) / max(2 * band.halfWidth, 0.000001), 0), 1)
        } else {
            t = min(max((along - (band.centerL - band.halfLength)) / max(2 * band.halfLength, 0.000001), 0), 1)
        }
        let color = band.colorStart + (band.colorEnd - band.colorStart) * t
        let alpha = color.w * band.alpha * cov
        return SIMD4<Float>(color.x * alpha, color.y * alpha, color.z * alpha, alpha)
    }

    private static func boxCoverage(_ p: Float, center: Float, half: Float, aa: Float, mode: UInt32) -> Float {
        let d = half - abs(p - center)
        let linear = min(max(d / max(aa, 0.000001) + 0.5, 0), 1)
        switch mode {
        case 1:
            return linear * linear * (3 - 2 * linear)
        case 2:
            return linear * linear * linear * (linear * (linear * 6 - 15) + 10)
        default:
            return linear
        }
    }
}

private enum BandFieldParseError: Error, CustomStringConvertible {
    case notObject

    var description: String {
        switch self {
        case .notObject: return "bands must be an object"
        }
    }
}

extension BandFieldManager {
    static func parse(_ value: StateValue, maxBands: Int) throws -> BandFieldState {
        guard case .object(let root) = value.value else { throw BandFieldParseError.notObject }
        let enabled = bool(root["enabled"], default: true)
        let xAmplitude = float(root["xAmplitudePx"], default: 0)
        let yAmplitude = float(root["yAmplitudePx"], default: 0)
        guard enabled else { return BandFieldState() }

        let layerValues: [StateValue.Value]
        if case .array(let layers)? = root["layers"] {
            layerValues = layers
        } else {
            layerValues = []
        }

        var layers: [BandFieldLayer] = []
        var totalBands = 0
        for layerValue in layerValues {
            guard case .object(let layerObject) = layerValue else { continue }
            let axis = axisValue(layerObject["axis"])
            let blendMode = blendModeValue(layerObject["blendMode"])
            let opacity = clamped(float(layerObject["opacity"], default: 1), 0, 1)
            guard case .array(let bandValues)? = layerObject["bands"] else { continue }
            var bands: [BandFieldBand] = []
            for bandValue in bandValues {
                guard totalBands < maxBands, case .object(let bandObject) = bandValue else { continue }
                bands.append(parseBand(bandObject))
                totalBands += 1
            }
            if !bands.isEmpty {
                layers.append(BandFieldLayer(axis: axis, blendMode: blendMode, opacity: opacity, bands: bands))
            }
        }

        return BandFieldState(
            enabled: enabled && !layers.isEmpty,
            xAmplitudePx: clamped(xAmplitude, -256, 256),
            yAmplitudePx: clamped(yAmplitude, -256, 256),
            layers: layers
        )
    }

    private static func parseBand(_ object: [String: StateValue.Value]) -> BandFieldBand {
        let colors = gradientEndpoints(object["gradient"])
        return BandFieldBand(
            center: clamped(float(object["center"], default: 0), -2, 2),
            halfWidth: max(0.0001, clamped(float(object["halfWidth"], default: 0.1), 0, 4)),
            featherW: max(0, clamped(float(object["featherW"], default: 0.001), 0, 2)),
            featherWMode: featherModeValue(object["featherWMode"]),
            centerL: clamped(float(object["centerL"], default: 0), -2, 2),
            halfLength: max(0.0001, clamped(float(object["halfLength"], default: 1.2), 0, 4)),
            featherL: max(0, clamped(float(object["featherL"], default: 0.001), 0, 2)),
            featherLMode: featherModeValue(object["featherLMode"]),
            alpha: clamped(float(object["alpha"], default: 1), 0, 1),
            colorStart: colors.0,
            colorEnd: colors.1,
            gradMode: gradModeValue(object["gradMode"]),
            dispersionPx: clamped(float(object["dispersionPx"], default: 0), -256, 256),
            rainbowBrightness: clamped(float(object["rainbowBrightness"], default: 1), 0, 8)
        )
    }

    private static func gradientEndpoints(_ value: StateValue.Value?) -> (SIMD4<Float>, SIMD4<Float>) {
        guard case .array(let stops)? = value, !stops.isEmpty else {
            return (SIMD4<Float>(1, 1, 1, 1), SIMD4<Float>(1, 1, 1, 1))
        }
        let first = colorFromStop(stops.first) ?? SIMD4<Float>(1, 1, 1, 1)
        let last = colorFromStop(stops.last) ?? first
        return (first, last)
    }

    private static func colorFromStop(_ value: StateValue.Value?) -> SIMD4<Float>? {
        if case .vector4(let color)? = value {
            return SIMD4<Float>(
                clamped(Float(color.x), 0, 1),
                clamped(Float(color.y), 0, 1),
                clamped(Float(color.z), 0, 1),
                clamped(Float(color.w), 0, 1)
            )
        }
        guard case .array(let parts)? = value else { return nil }
        if parts.count >= 2, case .vector4(let color) = parts[1] {
            return SIMD4<Float>(
                clamped(Float(color.x), 0, 1),
                clamped(Float(color.y), 0, 1),
                clamped(Float(color.z), 0, 1),
                clamped(Float(color.w), 0, 1)
            )
        }
        if parts.count >= 2, case .floatArray(let color) = parts[1], color.count >= 4 {
            return SIMD4<Float>(
                clamped(Float(color[0]), 0, 1),
                clamped(Float(color[1]), 0, 1),
                clamped(Float(color[2]), 0, 1),
                clamped(Float(color[3]), 0, 1)
            )
        }
        if parts.count >= 4 {
            return SIMD4<Float>(
                clamped(float(parts[0], default: 1), 0, 1),
                clamped(float(parts[1], default: 1), 0, 1),
                clamped(float(parts[2], default: 1), 0, 1),
                clamped(float(parts[3], default: 1), 0, 1)
            )
        }
        return nil
    }

    private static func axisValue(_ value: StateValue.Value?) -> UInt32 {
        if case .string(let raw)? = value, raw.lowercased() == "horizontal" { return 1 }
        return UInt32(clamped(float(value, default: 0), 0, 1))
    }

    private static func blendModeValue(_ value: StateValue.Value?) -> UInt32 {
        if case .string(let raw)? = value {
            switch raw.lowercased() {
            case "add": return 1
            case "subtract": return 2
            case "mix": return 3
            case "multiply": return 4
            case "screen": return 5
            default: return 0
            }
        }
        return UInt32(clamped(float(value, default: 0), 0, 5))
    }

    private static func gradModeValue(_ value: StateValue.Value?) -> UInt32 {
        if case .string(let raw)? = value, raw.lowercased() == "length" { return 1 }
        return UInt32(clamped(float(value, default: 0), 0, 1))
    }

    private static func featherModeValue(_ value: StateValue.Value?) -> UInt32 {
        if case .string(let raw)? = value {
            switch raw.lowercased() {
            case "smooth": return 1
            case "smoother": return 2
            default: return 0
            }
        }
        return UInt32(clamped(float(value, default: 0), 0, 2))
    }

    private static func bool(_ value: StateValue.Value?, default fallback: Bool) -> Bool {
        if case .bool(let bool)? = value { return bool }
        if case .float(let number)? = value { return number != 0 }
        if case .string(let string)? = value { return string.lowercased() != "false" }
        return fallback
    }

    private static func float(_ value: StateValue.Value?, default fallback: Float) -> Float {
        guard let value else { return fallback }
        return float(value, default: fallback)
    }

    private static func float(_ value: StateValue.Value, default fallback: Float) -> Float {
        if case .float(let number) = value, number.isFinite { return Float(number) }
        return fallback
    }

    private static func clamped(_ value: Float, _ lower: Float, _ upper: Float) -> Float {
        min(max(value, lower), upper)
    }
}

/// Context passed to override closures
struct RenderOverrideContext {
    let frameStamp: Int
    let audioSignal: Float
    let audioSignalProcessed: Double
    let inputs: [String: Any]
}

/// Optional overrides for render configuration properties.
/// nil = use UI value, non-nil = override
struct RenderConfigurationOverrides {
    // Chromatic Aberration
    var chromaticAberrationEnabled: Bool?
    var chromaticAberrationIntensity: Float?
    var chromaticAberrationRedOffset: Float?
    var chromaticAberrationGreenOffset: Float?
    var chromaticAberrationBlueOffset: Float?
    var chromaticAberrationRadialPower: Float?
    var chromaticAberrationUseRadialMode: Bool?
    var chromaticAberrationAngle: Float?
    var chromaticAberrationUseSpectralMode: Bool?
    var chromaticAberrationDispersionStrength: Float?
    var chromaticAberrationReferenceWavelength: Float?

    // Background & Blending
    var backgroundColor: SIMD3<Float>?  // Use SIMD for thread safety
    var blendRadius: Float?
    var blendIntensity: Float?
    var previousColorVisibility: Float?
    var lineColorStrength: Float?

    // Camera / projection
    var projectionMix: Float?
    var cameraDistance: Float?
    var orthographicProjectionHeight: Float?
    var fovDivision: Float?

    static let none = RenderConfigurationOverrides()

    /// Merges with another, preferring values from `other` when non-nil
    func merged(with other: RenderConfigurationOverrides) -> RenderConfigurationOverrides {
        var result = self
        result.chromaticAberrationEnabled = other.chromaticAberrationEnabled ?? self.chromaticAberrationEnabled
        result.chromaticAberrationIntensity = other.chromaticAberrationIntensity ?? self.chromaticAberrationIntensity
        result.chromaticAberrationRedOffset = other.chromaticAberrationRedOffset ?? self.chromaticAberrationRedOffset
        result.chromaticAberrationGreenOffset = other.chromaticAberrationGreenOffset ?? self.chromaticAberrationGreenOffset
        result.chromaticAberrationBlueOffset = other.chromaticAberrationBlueOffset ?? self.chromaticAberrationBlueOffset
        result.chromaticAberrationRadialPower = other.chromaticAberrationRadialPower ?? self.chromaticAberrationRadialPower
        result.chromaticAberrationUseRadialMode = other.chromaticAberrationUseRadialMode ?? self.chromaticAberrationUseRadialMode
        result.chromaticAberrationAngle = other.chromaticAberrationAngle ?? self.chromaticAberrationAngle
        result.chromaticAberrationUseSpectralMode = other.chromaticAberrationUseSpectralMode ?? self.chromaticAberrationUseSpectralMode
        result.chromaticAberrationDispersionStrength = other.chromaticAberrationDispersionStrength ?? self.chromaticAberrationDispersionStrength
        result.chromaticAberrationReferenceWavelength = other.chromaticAberrationReferenceWavelength ?? self.chromaticAberrationReferenceWavelength
        result.backgroundColor = other.backgroundColor ?? self.backgroundColor
        result.blendRadius = other.blendRadius ?? self.blendRadius
        result.blendIntensity = other.blendIntensity ?? self.blendIntensity
        result.previousColorVisibility = other.previousColorVisibility ?? self.previousColorVisibility
        result.lineColorStrength = other.lineColorStrength ?? self.lineColorStrength
        result.projectionMix = other.projectionMix ?? self.projectionMix
        result.cameraDistance = other.cameraDistance ?? self.cameraDistance
        result.orthographicProjectionHeight = other.orthographicProjectionHeight ?? self.orthographicProjectionHeight
        result.fovDivision = other.fovDivision ?? self.fovDivision
        return result
    }
}

/// Render overrides set from a script's `outputState`:
///
///     outputState.projectionMix = 0.5;                // 0 (ortho) ... 1 (perspective), clamped
///     outputState.cameraDistance = 3.0;
///     outputState.orthographicProjectionHeight = 2.5; // > 0
///     outputState.FOVDivision = 4.0;                  // > 0, field of view = pi / FOVDivision
///
/// Replaced as a whole after every successful script run, so a key that a run no longer
/// returns falls back to the Render Configurations value. Invalid values (non-numeric,
/// NaN/Inf, out of the allowed range) are ignored and also fall back. Written on main,
/// read on the render thread.
final class ScriptRenderOverrides {
    static let projectionMixKey = "projectionMix"
    static let cameraDistanceKey = "cameraDistance"
    static let orthographicProjectionHeightKey = "orthographicProjectionHeight"
    static let fovDivisionKey = "FOVDivision"
    static let keys: Set<String> = [projectionMixKey, cameraDistanceKey, orthographicProjectionHeightKey, fovDivisionKey]

    private let lock = NSLock()
    private var overrides = RenderConfigurationOverrides.none

    func apply(from outputState: [String: StateValue]) {
        let next = Self.parse(outputState)
        lock.lock(); overrides = next; lock.unlock()
    }

    func clear() {
        lock.lock(); overrides = .none; lock.unlock()
    }

    func current() -> RenderConfigurationOverrides {
        lock.lock(); defer { lock.unlock() }
        return overrides
    }

    static func parse(_ output: [String: StateValue]) -> RenderConfigurationOverrides {
        var result = RenderConfigurationOverrides()
        result.projectionMix = number(output[projectionMixKey]).map { min(max($0, 0), 1) }
        result.cameraDistance = number(output[cameraDistanceKey])
        result.orthographicProjectionHeight = number(output[orthographicProjectionHeightKey]).flatMap { $0 > 0 ? $0 : nil }
        result.fovDivision = number(output[fovDivisionKey]).flatMap { $0 > 0 ? $0 : nil }
        return result
    }

    private static func number(_ value: StateValue?) -> Float? {
        guard case .float(let d)? = value?.value, d.isFinite,
              abs(d) <= Double(Float.greatestFiniteMagnitude) else { return nil }
        return Float(d)
    }
}
