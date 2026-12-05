//
//  SceneInput.swift
//  HyperobjectsMacOS
//
//  Created by Erwin Hoogerwoord on 11/10/2024.
//

import Foundation
import SwiftUI
import AppKit
import QuartzCore
import simd

final class SceneInput: ObservableObject, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String
    var type: InputType
    var inputGroupName: String?
    
    private struct HistoryEntry {
        let t: CFTimeInterval
        let value: Any
    }
    
    private var history: [HistoryEntry] = []
    /// How far back `getHistoryValue` can look. Guarded by `historyLock`.
    private var historyWindow: CFTimeInterval = 30.0
    /// `addValueChange` trims in batches: only once the oldest entry is this far outside the
    /// window, so the O(n) removal does not run on every append.
    private static let historyTrimSlack: CFTimeInterval = 5.0

    // Geometry generation runs on a background queue and calls getHistoryValue (binary
    // search through `history`). Main thread concurrently mutates `history` via
    // value.didSet → recordValueChange and via addValueChange replay. This lock
    // serializes those.
    private let historyLock = NSLock()
    
    
    var value: Any {
        didSet {
            if SceneInput.valueKey(oldValue) != SceneInput.valueKey(value) {
                recordValueChange()
            }
        }
    }
    var init_value: Any
    var audioSmoothedSource: Int = -1 // Negative 1 is the main source, others are specific smoothings
    var init_audioSmoothedSource: Int = -1
    
    var audioDelay: Float = 0.0
    var init_audioDelay: Float = 0.0
    
    var presetValues: [String: Any] = [:]
    var range: ClosedRange<Float> = 0...1
    var audioReactive: Bool = false
    var audioAmplificationAddition: Float = 0.0
    var audioAmplificationAdditionRange: ClosedRange<Float> = 0...1
    var audioAmplificationMultiplication: Float = 0.0
    var audioAmplificationMultiplicationRange: ClosedRange<Float> = 0...1
    var audioAmplificationMultiplicationOffset: Float = 1.0
    var audioAmplificationMultiplicationOffsetRange: ClosedRange<Float> = -1...1
    
    var init_audioAmplificationAddition: Float = 0.0
    var init_audioAmplificationAdditionRange: ClosedRange<Float> = 0...1
    var init_audioAmplificationMultiplication: Float = 0.0
    var init_audioAmplificationMultiplicationRange: ClosedRange<Float> = 0...1
    var init_audioAmplificationMultiplicationOffset: Float = 1.0
    var init_audioAmplificationMultiplicationOffsetRange: ClosedRange<Float> = -1...1
    
    var tickValueAdjustment: Double = 0.0
    var tickValueAdjustmentRange: ClosedRange<Double> = 0...1
    var tickValueAudioAdjustment: Double = 0.0
    var tickValueAudioAdjustmentRange: ClosedRange<Double> = 0...1
    var tickValueAudioAdjustmentOffset: Double = 0.0
    var tickValueAudioAdjustmentOffsetRange: ClosedRange<Double> = -1...1
    
    var init_tickValueAdjustment: Double = 0.0
    
    
    private enum ValueKey: Equatable {
        case num(Float), bool(Bool), str(String)
        case color(r: Float, g: Float, b: Float, a: Float)
        case lines(hash: Int)
        case none
    }
    
    private static func valueKey(_ any: Any) -> ValueKey {
        switch any {
        case let v as Float: return .num(v)
        case let v as Double: return .num(Float(v))
        case let v as Int: return .num(Float(v))
        case let v as Bool: return .bool(v)
        case let v as String: return .str(v)
        case let v as Color: let ns = NSColor(v).usingColorSpace(.sRGB) ?? NSColor.black
            return .color(r: Float(ns.redComponent), g: Float(ns.greenComponent), b: Float(ns.blueComponent), a: Float(ns.alphaComponent))
        case let v as [Line]: return .lines(hash: hashLines(v))
        default:
            return .str(String(describing: any))
        }
    }

    private static func hashLines(_ lines: [Line]) -> Int {
        var hasher = Hasher()
        hasher.combine(lines.count)
        for line in lines {
            hashLine(line, into: &hasher)
        }
        return hasher.finalize()
    }

    private static func hashLine(_ line: Line, into hasher: inout Hasher) {
        hasher.combine(line.pathID)
        hasher.combine(line.degree)
        hashVector(line.startPoint, into: &hasher)
        hashVector(line.endPoint, into: &hasher)
        hashVector(line.colorStart, into: &hasher)
        hashVector(line.colorStartOuterLeft, into: &hasher)
        hashVector(line.colorStartOuterRight, into: &hasher)
        hashVector(line.colorEnd, into: &hasher)
        hashVector(line.colorEndOuterLeft, into: &hasher)
        hashVector(line.colorEndOuterRight, into: &hasher)
        hasher.combine(line.sigmoidSteepness0)
        hasher.combine(line.sigmoidMidpoint0)
        hasher.combine(line.sigmoidSteepness1)
        hasher.combine(line.sigmoidMidpoint1)
        hasher.combine(line.lineWidthStart)
        hasher.combine(line.lineWidthEnd)
        hasher.combine(line.noiseFloor)
        hasher.combine(line.colorMode)
        hashVector(line.distanceColoring.nearColor, into: &hasher)
        hashVector(line.distanceColoring.farColor, into: &hasher)
        hasher.combine(line.distanceColoring.farDistance)
        hasher.combine(line.distanceColoring.steepness)
        hasher.combine(line.distanceColoring.offset)
        hasher.combine(line.lineCapStart)
        hasher.combine(line.lineCapEnd)
        hasher.combine(line.controlPoints.count)
        for controlPoint in line.controlPoints {
            hashVector(controlPoint, into: &hasher)
        }
    }

    private static func hashVector(_ vector: SIMD3<Float>, into hasher: inout Hasher) {
        hasher.combine(vector.x)
        hasher.combine(vector.y)
        hasher.combine(vector.z)
    }

    private static func hashVector(_ vector: SIMD4<Float>, into hasher: inout Hasher) {
        hasher.combine(vector.x)
        hasher.combine(vector.y)
        hasher.combine(vector.z)
        hasher.combine(vector.w)
    }
    
    
    static func == (l: SceneInput, r: SceneInput) -> Bool {
        l.id == r.id &&
        l.name == r.name &&
        l.type == r.type &&
        l.inputGroupName == r.inputGroupName &&
        l.range == r.range &&
        l.audioReactive == r.audioReactive &&
        l.audioAmplificationAddition == r.audioAmplificationAddition &&
        l.audioAmplificationMultiplication == r.audioAmplificationMultiplication &&
        l.audioAmplificationMultiplicationOffset == r.audioAmplificationMultiplicationOffset &&
        l.tickValueAdjustment == r.tickValueAdjustment &&
        l.tickValueAudioAdjustment == r.tickValueAudioAdjustment &&
        l.tickValueAudioAdjustmentOffset == r.tickValueAudioAdjustmentOffset &&
        SceneInput.valueKey(l.value) == SceneInput.valueKey(r.value)
    }
    
    
    
    init(name: String,
         type: InputType,
         inputGroupName: String? = nil,
         value: Any = 0.0,
         presetValues: [String: Any] = [:],
         range: ClosedRange<Float> = 0...1,
         audioReactive: Bool = false,
         audioAmplificationAddition: Float = 0.0,
         audioAmplificationAdditionRange: ClosedRange<Float> = 0...1,
         audioAmplificationMultiplication: Float = 0.0,
         audioAmplificationMultiplicationRange: ClosedRange<Float> = 0...1,
         audioAmplificationMultiplicationOffset: Float = 1.0,
         audioAmplificationMultiplicationOffsetRange: ClosedRange<Float> = -1...1,
         audioDelay: Float = 0.0,
         tickValueAdjustment: Double = 0.0,
         tickValueAdjustmentRange: ClosedRange<Double> = 0...1,
         tickValueAudioAdjustment: Double = 0.0,
         tickValueAudioAdjustmentRange: ClosedRange<Double> = 0...1,
         tickValueAudioAdjustmentOffset: Double = 0.0
    ) {
        self.name = name
        self.type = type
        self.inputGroupName = inputGroupName
        
        self.value = value
        self.init_value = value
        
        self.presetValues = presetValues
        self.range = range
        self.audioReactive = audioReactive
        self.audioAmplificationAddition = audioAmplificationAddition
        self.audioAmplificationAdditionRange = audioAmplificationAdditionRange
        self.audioAmplificationMultiplication = audioAmplificationMultiplication
        self.audioAmplificationMultiplicationRange = audioAmplificationMultiplicationRange
        self.audioAmplificationMultiplicationOffset = audioAmplificationMultiplicationOffset
        self.audioAmplificationMultiplicationOffsetRange = audioAmplificationMultiplicationOffsetRange
        self.audioDelay = audioDelay
        
        self.init_audioAmplificationAddition = audioAmplificationAddition
        self.init_audioAmplificationAdditionRange = audioAmplificationAdditionRange
        self.init_audioAmplificationMultiplication = audioAmplificationMultiplication
        self.init_audioAmplificationMultiplicationRange = audioAmplificationMultiplicationRange
        self.init_audioAmplificationMultiplicationOffset = audioAmplificationMultiplicationOffset
        self.init_audioAmplificationMultiplicationOffsetRange = audioAmplificationMultiplicationOffsetRange
        self.init_audioDelay = audioDelay
        
        self.tickValueAdjustment = tickValueAdjustment
        self.tickValueAdjustmentRange = tickValueAdjustmentRange
        self.tickValueAudioAdjustment = tickValueAudioAdjustment
        self.tickValueAudioAdjustmentRange = tickValueAudioAdjustmentRange
        self.tickValueAudioAdjustmentOffset = tickValueAudioAdjustmentOffset
        
        self.init_tickValueAdjustment = tickValueAdjustment
        
        
        recordValueChange(force: true)
    }
    
    func getHistoryValue(millisecondsAgo ms: Double) -> Any {
        let target = CACurrentMediaTime() - (ms / 1000.0)
        historyLock.lock()
        defer { historyLock.unlock() }
        guard let idx = indexOfClosestTimestampLocked(to: target) else {
            // history is empty — fall back to current value (read outside the lock
            // would race, but `value: Any` is set on main and read here on the
            // geometry queue; that race exists today regardless of this lock and
            // would need a separate fix if it manifests).
            return value
        }
        return history[idx].value
    }

    private func recordValueChange(force: Bool = false) {
        let t = CACurrentMediaTime()
        historyLock.lock()
        defer { historyLock.unlock() }
        if !force, let last = history.last, SceneInput.valueKey(last.value) == SceneInput.valueKey(value) {
            return
        }
        history.append(HistoryEntry(t: t, value: normalizeForHistory(value)))
        trimHistoryLocked(olderThan: t - historyWindow)
    }

    /// Appends a history entry regardless of whether the value changed. Called for every float
    /// input on every geometry pass, so it has to keep the history bounded itself.
    func addValueChange(value: Any, at time: CFTimeInterval = CACurrentMediaTime()) {
        historyLock.lock()
        history.append(HistoryEntry(t: time, value: normalizeForHistory(value)))
        if let first = history.first, first.t < time - historyWindow - Self.historyTrimSlack {
            trimHistoryLocked(olderThan: time - historyWindow)
        }
        historyLock.unlock()
    }

    /// Drops all history and keeps only the current value, as if the input always had it.
    /// Used for a newly created scripted object, so delayed lookups do not see the defaults.
    func collapseHistoryToCurrentValue() {
        let t = CACurrentMediaTime()
        historyLock.lock()
        history.removeAll(keepingCapacity: true)
        history.append(HistoryEntry(t: t, value: normalizeForHistory(value)))
        historyLock.unlock()
    }

    /// Shortens or lengthens the history window (seconds).
    func setHistoryWindow(_ seconds: CFTimeInterval) {
        historyLock.lock()
        historyWindow = max(seconds, 0)
        historyLock.unlock()
    }

    /// Number of stored history entries (diagnostics and tests).
    var historyCount: Int {
        historyLock.lock(); defer { historyLock.unlock() }
        return history.count
    }

    /// Coerce a value to the input's canonical type before storing in history.
    /// Generators force-cast `getHistoryValue(...)` results (e.g. `as! Float` in
    /// CubeGenerator). Without normalization, writes from different paths leave
    /// mixed Int/Double/Float entries in history and the cast traps.
    /// Canonical types: .float → Float, .integer → Int. Others pass through.
    private func normalizeForHistory(_ raw: Any) -> Any {
        switch type {
        case .float:
            if let v = raw as? Float  { return v }
            if let v = raw as? Double { return Float(v) }
            if let v = raw as? Int    { return Float(v) }
            return raw
        case .integer:
            if let v = raw as? Int    { return v }
            if let v = raw as? Double { return Int(v) }
            if let v = raw as? Float  { return Int(v) }
            return raw
        default:
            // .statefulFloat keeps Double (canonical for that type)
            // .colorInput / .lines / .string pass through
            return raw
        }
    }

    // Caller must hold historyLock.
    private func trimHistoryLocked(olderThan cutoff: TimeInterval) {
        if let firstKeep = history.firstIndex(where: { $0.t >= cutoff }) {
            if firstKeep > 0 { history.removeFirst(firstKeep) }
        } else {
            history.removeAll(keepingCapacity: true)
        }
    }

    // Caller must hold historyLock.
    private func indexOfClosestTimestampLocked(to target: CFTimeInterval) -> Int? {
        guard !history.isEmpty else { return nil }

        var lo = 0
        var hi = history.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if history[mid].t < target {
                lo = mid + 1
            } else {
                hi = mid
            }
        }

        if lo == 0 { return 0 }
        if lo == history.count { return history.count - 1 }

        let prev = history[lo - 1].t
        let next = history[lo].t
        return (target - prev) <= (next - target) ? (lo - 1) : lo
    }
    
    
    func valueAsFloat() -> Float {
        if self.value is Float {
            return self.value as! Float
        } else if self.value is Double {
            return Float(self.value as! Double)
        } else if self.value is Int {
            return Float(self.value as! Int)
        }
        return Float(0.0)
    }

    func valueAsLines() -> [Line] {
        if self.type == .lines {
            if let linesValue = self.value as? [Line] {
                return self.value as! [Line]
            }
        }
        return []
    }
    
    func combinedValueAsFloat(audioSignal: Float = 0.0) -> Float {
        return self.valueAsFloat()
            * (audioAmplificationMultiplicationOffset + self.audioAmplificationMultiplication * audioSignal)
            + self.audioAmplificationAddition * audioSignal
    }
    
    
    func toStateValue() -> StateValue {
        return stateValue(for: self.value)
    }

    /// The scene's authored starting value for this input, in the same shape as `toStateValue()`.
    func initialStateValue() -> StateValue {
        return stateValue(for: self.init_value)
    }

    private func stateValue(for value: Any) -> StateValue {
        if self.type == .integer {
            // JS has no separate int type, so integers cross the bridge as plain numbers.
            if let intValue = value as? Int {
                return StateValue(value: .float(Double(intValue)))
            }
            if let doubleValue = value as? Double {
                return StateValue(value: .float(doubleValue.rounded()))
            }
            if let floatValue = value as? Float {
                return StateValue(value: .float(Double(floatValue).rounded()))
            }
        } else if self.type == .float {
            if let floatValue = value as? Double {
                return StateValue(value: .float(floatValue))
            }
            if let floatValue = value as? Float {
                return StateValue(value: .float(Double(floatValue)))
            }
        } else if self.type == .colorInput {
            let color = value as! Color
            let colorVec = color.asSIMD4()
            return StateValue(value: .vector4(colorVec))
        } else if self.type == .lines {
            let lines: [Line] = (value as? [Line]) ?? []
            return StateValue(value: .lineSegments(lines.map { line in
                return LineStateValue(
                    start: SIMD3<Double>(
                        Double(line.startPoint.x),
                        Double(line.startPoint.y),
                        Double(line.startPoint.z)
                    ),
                    end: SIMD3<Double>(
                        Double(line.endPoint.x),
                        Double(line.endPoint.y),
                        Double(line.endPoint.z)
                    ),
                    lineWidthStart: Double(line.lineWidthStart),
                    lineWidthEnd: Double(line.lineWidthEnd),
                    colorStart: SIMD4<Double>(
                        Double(line.colorStart.x),
                        Double(line.colorStart.y),
                        Double(line.colorStart.z),
                        Double(line.colorStart.w)
                    ),
                    colorEnd: SIMD4<Double>(
                        Double(line.colorEnd.x),
                        Double(line.colorEnd.y),
                        Double(line.colorEnd.z),
                        Double(line.colorEnd.w)
                    ),
                    colorMode: line.colorMode.rawValue,
                    nearColor: SIMD4<Double>(line.distanceColoring.nearColor),
                    farColor: SIMD4<Double>(line.distanceColoring.farColor),
                    farDistance: Double(line.distanceColoring.farDistance),
                    distanceSteepness: Double(line.distanceColoring.steepness),
                    distanceOffset: Double(line.distanceColoring.offset),
                    lineCapStart: line.lineCapStart.rawValue,
                    lineCapEnd: line.lineCapEnd.rawValue
                )
            }))
        } else if self.type == .string {
            if let stringValue = value as? String {
                return StateValue(value: .string(stringValue))
            }
        }
        return StateValue(value: .float(0.0))
    }
    
    func resetToInitialValues() {
        self.value = self.init_value
        self.audioAmplificationAddition = self.init_audioAmplificationAddition
        self.audioAmplificationMultiplication = self.init_audioAmplificationMultiplication
        self.audioAmplificationMultiplicationOffset = self.init_audioAmplificationMultiplicationOffset
        self.audioDelay = self.init_audioDelay
        self.tickValueAdjustment = self.init_tickValueAdjustment
        self.audioSmoothedSource = self.init_audioSmoothedSource

    }
}


extension Color {
    /// Converts a SwiftUI Color to a SIMD4<Double> [r, g, b, a] vector on macOS.
    func asSIMD4() -> SIMD4<Double> {
        // Convert SwiftUI Color → NSColor in a calibrated RGB color space
        let nsColor = NSColor(self).usingColorSpace(.deviceRGB) ?? .black
        
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        
        nsColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        
        return SIMD4<Double>(
            Double(red),
            Double(green),
            Double(blue),
            Double(alpha)
        )
    }
}

