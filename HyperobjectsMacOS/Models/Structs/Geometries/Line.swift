//
//  Line.swift
//  HyperobjectsMacOS
//
//  Created by Erwin Hoogerwoord on 11/10/2024.
//

import Foundation
import simd

/// How the line shader colours a line. The raw values are the names used by scene inputs and
/// live-coding scripts.
enum LineColorMode: String, CaseIterable, Identifiable {
    /// `colorStart` → `colorEnd` along the line.
    case endpointGradient = "endpointGradient"
    /// `distanceColoring.nearColor` → `farColor`, by a sigmoid of each pixel's distance from the camera.
    case cameraDistance = "cameraDistance"

    var id: String { self.rawValue }

    /// The matching LINE_COLOR_MODE_* constant of definitions.h.
    var shaderValue: UInt32 {
        switch self {
        case .endpointGradient: return LINE_COLOR_MODE_ENDPOINT_GRADIENT
        case .cameraDistance: return LINE_COLOR_MODE_CAMERA_DISTANCE
        }
    }
}

/// How one end of a line looks. The raw values are the names used by scene inputs and
/// live-coding scripts.
enum LineCap: String, CaseIterable, Identifiable {
    /// A half disc around the end point (radius: the line's half width there).
    case round = "round"
    /// Cut square to the line exactly at the end point, on screen.
    case flat = "flat"

    var id: String { self.rawValue }
}

/// Settings of `LineColorMode.cameraDistance`. Distance is planar view depth: the distance from
/// the camera along its viewing direction.
struct LineDistanceColoring: Equatable {
    /// Colour at the camera (distance 0).
    var nearColor: SIMD4<Float> = SIMD4<Float>(1.0, 1.0, 1.0, 1.0)
    /// Colour at `farDistance` and beyond.
    var farColor: SIMD4<Float> = SIMD4<Float>(0.0, 0.0, 0.0, 1.0)
    /// Distance (world units) at which the colour reaches `farColor`.
    var farDistance: Float = 10.0
    /// Steepness of the sigmoid; ~0 blends linearly, higher values sharpen the transition. Very
    /// large values (~2000 and up) make a hard edge at `offset`, which the shader keeps about
    /// one pixel wide (anti-aliased).
    var steepness: Float = 6.0
    /// Midpoint of the sigmoid as a fraction of `farDistance` (0.5 = halfway).
    var offset: Float = 0.5

    /// The settings for the shader, made finite: scripts can send Infinity or NaN, and the
    /// shader is compiled with fast math, which assumes neither occurs.
    var shaderParams: LineColorParams {
        func finite(_ value: Float, in range: ClosedRange<Float>, nan: Float) -> Float {
            value.isNaN ? nan : min(max(value, range.lowerBound), range.upperBound)
        }
        return LineColorParams(mode: LineColorMode.cameraDistance.shaderValue,
                               farDistance: finite(farDistance, in: 1e-4...1e6, nan: 10),
                               steepness: finite(steepness, in: -1e6...1e6, nan: 0),
                               offset: finite(offset, in: -100...100, nan: 0.5))
    }
}

/// Swift copy of `cameraDistanceSigmoid` in Shaders.metal (keep the two in sync): blend factor
/// from near (0) to far (1) colour for `u` = distance / farDistance. A logistic curve rescaled so
/// it is exactly 0 at the camera and exactly 1 at the far distance and beyond; a very large
/// steepness is a hard step at `offset`. `uPerPixel` (change of `u` over one pixel) caps the
/// steepness so the central 12%...88% of the transition stays at least a pixel wide.
func cameraDistanceSigmoid(_ u: Float, steepness: Float, offset: Float, uPerPixel: Float = 0) -> Float {
    var u = min(max(u, 0), 1)
    // The rescaled curve is the same for k and -k. Its central band is 4 / k wide in u.
    let k = min(abs(steepness), 1e6, 4 / max(uPerPixel, 1e-9))
    if k < 1e-3 { return u }             // the limit of a flat logistic is a linear blend
    var o = min(max(offset, -100), 100)
    // f(u; o) = 1 - f(1 - u; 1 - o): evaluate with the midpoint at 0.5 or beyond.
    let mirrored = o < 0.5
    if mirrored { u = 1 - u; o = 1 - o }
    let f: Float
    if o <= 1 {
        // Midpoint inside the range: s0 <= 0.5 <= s1, so s1 - s0 stays clear of 0.
        func logistic(_ x: Float) -> Float { 1 / (1 + exp(min(max(-x, -80), 80))) }
        let s = logistic(k * (u - o))
        let s0 = logistic(-k * o)
        let s1 = logistic(k * (1 - o))
        f = (s - s0) / (s1 - s0)
    } else {
        // Midpoint beyond the far distance: s, s0 and s1 all lie on the lower tail and can
        // underflow together. Their ratios to s1 only take exp of values <= 0, for any k.
        let a = k * (u - o), b = k * (1 - o), c = -k * o
        let rs = exp(a - b) * (1 + exp(b)) / (1 + exp(a))
        let r0 = exp(c - b) * (1 + exp(b)) / (1 + exp(c))
        f = (rs - r0) / (1 - r0)
    }
    let clamped = min(max(f, 0), 1)
    return mirrored ? 1 - clamped : clamped
}

private var idIncrement: Int = 100000

struct Line: Geometry {
    let id = UUID()
    var pathID = Int(0)
    let type: GeometryType = .line
    var startPoint: SIMD3<Float>
    var endPoint: SIMD3<Float>
    var degree: Int = 1;
    var controlPoints: [SIMD3<Float>] = []
    var colorStart: SIMD4<Float> = SIMD4<Float>(1.0, 1.0, 1.0, 1.0)
    var colorStartOuterLeft: SIMD4<Float> = SIMD4<Float>(1.0, 1.0, 1.0, 1.0)
    var colorStartOuterRight: SIMD4<Float> = SIMD4<Float>(1.0, 1.0, 1.0, 1.0)
    
    var colorEnd: SIMD4<Float> = SIMD4<Float>(1.0, 1.0, 1.0, 1.0)
    var colorEndOuterLeft: SIMD4<Float> = SIMD4<Float>(1.0, 1.0, 1.0, 1.0)
    var colorEndOuterRight: SIMD4<Float> = SIMD4<Float>(1.0, 1.0, 1.0, 1.0)
    
    var sigmoidSteepness0: Float = 6.0
    var sigmoidMidpoint0: Float = 0.5
    var sigmoidSteepness1: Float = 6.0
    var sigmoidMidpoint1: Float = 0.5
    
    var lineWidthStart: Float = 0.6
    var lineWidthEnd: Float = 0.6
    var noiseFloor: Float = 1.0

    var colorMode: LineColorMode = .endpointGradient
    /// Used when `colorMode` is `.cameraDistance`.
    var distanceColoring = LineDistanceColoring()

    /// Each end separately, so a path made of several lines can be flat at its two outer ends
    /// and stay round (seamless) where its lines meet.
    var lineCapStart: LineCap = .round
    var lineCapEnd: LineCap = .round

    init(startPoint: SIMD3<Float>,
         endPoint: SIMD3<Float>,
         degree: Int = 1,
         controlPoints: [SIMD3<Float>] = [],
         colorStart: SIMD4<Float> = SIMD4<Float>(1.0, 1.0, 1.0, 1.0),
         colorStartOuterLeft: SIMD4<Float> = SIMD4<Float>(1.0, 1.0, 1.0, 1.0),
         colorStartOuterRight: SIMD4<Float> = SIMD4<Float>(1.0, 1.0, 1.0, 1.0),
         colorEnd: SIMD4<Float> = SIMD4<Float>(1.0, 1.0, 1.0, 1.0),
         colorEndOuterLeft: SIMD4<Float> = SIMD4<Float>(1.0, 1.0, 1.0, 1.0),
         colorEndOuterRight: SIMD4<Float> = SIMD4<Float>(1.0, 1.0, 1.0, 1.0),
         sigmoidSteepness0: Float = 6.0,
         sigmoidMidpoint0: Float = 0.5,
         sigmoidSteepness1: Float = 6.0,
         sigmoidMidpoint1: Float = 0.5,
         lineWidthStart: Float = 0.6,
         lineWidthEnd: Float = 0.6,
         noiseFloor: Float = 1.0,
         colorMode: LineColorMode = .endpointGradient,
         distanceColoring: LineDistanceColoring = LineDistanceColoring(),
         lineCapStart: LineCap = .round,
         lineCapEnd: LineCap = .round) {
        self.pathID = idIncrement
        self.startPoint = startPoint
        self.endPoint = endPoint
        self.degree = degree
        self.controlPoints = controlPoints
        self.colorStart = colorStart
        self.colorEnd = colorEnd
        self.colorStartOuterLeft = colorStartOuterLeft
        self.colorEndOuterLeft = colorEndOuterLeft
        self.colorStartOuterRight = colorStartOuterRight
        self.colorEndOuterRight = colorEndOuterRight
        self.sigmoidSteepness0 = sigmoidSteepness0
        self.sigmoidMidpoint0 = sigmoidMidpoint0
        self.sigmoidSteepness1 = sigmoidSteepness1
        self.sigmoidMidpoint1 = sigmoidMidpoint1
        self.lineWidthStart = lineWidthStart
        self.lineWidthEnd = lineWidthEnd
        self.noiseFloor = noiseFloor
        self.colorMode = colorMode
        self.distanceColoring = distanceColoring
        self.lineCapStart = lineCapStart
        self.lineCapEnd = lineCapEnd

        idIncrement += 1
    }
    
    func getPoints() -> [SIMD3<Float>] {
        return [startPoint, endPoint]
    }
    
    
    mutating func applyMatrix(_ matrix: matrix_float4x4) -> Line {
        let vecStartRotated = matrix * SIMD4<Float>(startPoint.x, startPoint.y, startPoint.z, 1.0)
        let vecEndRotated = matrix * SIMD4<Float>(endPoint.x, endPoint.y, endPoint.z, 1.0)
        startPoint = SIMD3<Float>(vecStartRotated.x, vecStartRotated.y, vecStartRotated.z)
        endPoint = SIMD3<Float>(vecEndRotated.x, vecEndRotated.y, vecEndRotated.z)
        // Iterate over control points
        for (i, point) in controlPoints.enumerated() {
            let vecRotated = matrix * SIMD4<Float>(point.x, point.y, point.z, 1.0)
            controlPoints[i] = SIMD3<Float>(vecRotated.x, vecRotated.y, vecRotated.z)
        }
        return self
    }
    
    func initBasic(p1: SIMD3<Float>, p2: SIMD3<Float>) -> Line {
        return Line(startPoint: p1, endPoint: p2)
    }
    
    func initWithColor(p1: SIMD3<Float>, p2: SIMD3<Float>, c: SIMD4<Float>) -> Line {
        var l = self.initBasic(p1: p1, p2: p2)
        l.colorStart = c
        l.colorStartOuterLeft = c
        l.colorStartOuterRight = c
        l.colorEnd = c
        l.colorEndOuterLeft = c
        l.colorEndOuterRight = c
        return l
    }
    
    mutating func setBasicEndPointColors(startColor: SIMD4<Float>, endColor: SIMD4<Float>) -> Line {
        self.colorStart = startColor
        self.colorStartOuterLeft = startColor
        self.colorStartOuterRight = startColor
        self.colorEnd = endColor
        self.colorEndOuterLeft = endColor
        self.colorEndOuterRight = endColor
        return self
    }

    /// Switches the line to `.cameraDistance` colouring with these settings.
    mutating func setCameraDistanceColors(_ coloring: LineDistanceColoring) -> Line {
        self.colorMode = .cameraDistance
        self.distanceColoring = coloring
        return self
    }

    /// Sets both ends. Chainable, like the colour setters.
    mutating func setLineCaps(_ cap: LineCap) -> Line {
        self.lineCapStart = cap
        self.lineCapEnd = cap
        return self
    }

    /// The LINE_CAP_FLAT_* bits the line shader receives.
    var shaderCapFlags: UInt32 {
        (lineCapStart == .flat ? LINE_CAP_FLAT_START : 0) | (lineCapEnd == .flat ? LINE_CAP_FLAT_END : 0)
    }

    /// The two colour slots and colour parameters the line shader receives. In
    /// `.cameraDistance` mode the slots carry the near and far colours.
    var shaderColors: (start: SIMD4<Float>, end: SIMD4<Float>, params: LineColorParams) {
        switch colorMode {
        case .endpointGradient:
            return (colorStart, colorEnd,
                    LineColorParams(mode: LineColorMode.endpointGradient.shaderValue, farDistance: 1, steepness: 0, offset: 0))
        case .cameraDistance:
            return (distanceColoring.nearColor, distanceColoring.farColor, distanceColoring.shaderParams)
        }
    }

    func interpolate(t: Float) -> SIMD3<Float> {
        switch degree {
        case 1:
            return mix(startPoint, endPoint, t: t)
        case 2:
            guard controlPoints.count >= 1 else { return mix(startPoint, endPoint, t: t)}
            let p0 = startPoint
            let p1 = controlPoints[0]
            let p2 = endPoint
            let a = mix(p0, p1, t: t)
            let b = mix(p1, p2, t: t)
            return mix(a, b, t: t)
        case 3:
            guard controlPoints.count >= 2 else { return mix(startPoint, endPoint, t: t) }
            let p0 = startPoint
            let p1 = controlPoints[0]
            let p2 = controlPoints[1]
            let p3 = endPoint
            let a = mix(p0, p1, t: t)
            let b = mix(p1, p2, t: t)
            let c = mix(p2, p3, t: t)
            let d = mix(a, b, t: t)
            let e = mix(b, c, t: t)
            return mix(d, e, t: t)
        default:
            return mix(startPoint, endPoint, t: t)
        }
    }
    
    func length() -> Double {
        if degree == 1 || controlPoints.isEmpty {
            // Straight line case
            let diff = endPoint - startPoint
            return Double(sqrt(diff.x * diff.x + diff.y * diff.y + diff.z * diff.z))
        } else {
            // Bézier curve case - use numerical approximation
            return approximateBezierLength()
        }
    }
    
    func direction() -> SIMD3<Float> {
        return simd_normalize(endPoint - startPoint)
    }
    
    func midPoint() -> SIMD3<Float> {
        0.5 * (endPoint + startPoint)
    }
    
    
    private func approximateBezierLength(segments: Int = 100) -> Double {
        var totalLength: Double = 0.0
        let step = 1.0 / Double(segments)
        
        var previousPoint = evaluateBezier(t: 0.0)
        
        for i in 1...segments {
            let t = Double(i) * step
            let currentPoint = evaluateBezier(t: t)
            
            let diff = currentPoint - previousPoint
            let segmentLength = sqrt(diff.x * diff.x + diff.y * diff.y + diff.z * diff.z)
            totalLength += Double(segmentLength)
            
            previousPoint = currentPoint
        }
        
        return totalLength
    }

    private func evaluateBezier(t: Double) -> SIMD3<Float> {
        let ft = Float(t)
        
        if degree == 2 {
            // Quadratic Bézier: B(t) = (1-t)²P₀ + 2(1-t)tP₁ + t²P₂
            guard controlPoints.count >= 1 else { return startPoint }
            
            let oneMinusT = 1.0 - ft
            let oneMinusTSquared = oneMinusT * oneMinusT
            let tSquared = ft * ft
            let twoOneMinusTt = 2.0 * oneMinusT * ft
            
            return oneMinusTSquared * startPoint +
                   twoOneMinusTt * controlPoints[0] +
                   tSquared * endPoint
                   
        } else if degree == 3 {
            // Cubic Bézier: B(t) = (1-t)³P₀ + 3(1-t)²tP₁ + 3(1-t)t²P₂ + t³P₃
            guard controlPoints.count >= 2 else { return startPoint }
            
            let oneMinusT = 1.0 - ft
            let oneMinusTCubed = oneMinusT * oneMinusT * oneMinusT
            let tCubed = ft * ft * ft
            let threeOneMinusTSquaredT = 3.0 * oneMinusT * oneMinusT * ft
            let threeOneMinusTtSquared = 3.0 * oneMinusT * ft * ft
            
            return oneMinusTCubed * startPoint +
                   threeOneMinusTSquaredT * controlPoints[0] +
                   threeOneMinusTtSquared * controlPoints[1] +
                   tCubed * endPoint
                   
        } else {
            // For higher degree curves, use De Casteljau's algorithm
            return evaluateBezierDeCasteljau(t: ft)
        }
    }

    private func evaluateBezierDeCasteljau(t: Float) -> SIMD3<Float> {
        var points: [SIMD3<Float>] = [startPoint] + controlPoints + [endPoint]
        
        // De Casteljau's algorithm
        for i in 1...degree {
            for j in 0..<(degree - i + 1) {
                points[j] = (1.0 - t) * points[j] + t * points[j + 1]
            }
        }
        
        return points[0]
    }

    func subdivide(at t: Float) -> (Line, Line) {
        let midPoint = interpolate(t: t)
        
        var firstLine = Line(
            startPoint: startPoint,
            endPoint: midPoint,
            degree: degree,
            controlPoints: []
        )
        
        var secondLine = Line(
            startPoint: midPoint,
            endPoint: endPoint,
            degree: degree,
            controlPoints: []
        )
        // The outer ends keep their caps; the new joint stays round, so it shows no seam.
        firstLine.lineCapStart = lineCapStart
        secondLine.lineCapEnd = lineCapEnd

        // Calculate new control points for first line
        if degree >= 2 {
            let cp1 = controlPoints[0]
            let newCP1 = mix(startPoint, cp1, t: t)
            firstLine.controlPoints.append(newCP1)
        }
        
        if degree == 3 {
            let cp1 = controlPoints[0]
            let cp2 = controlPoints[1]
            let newCP1 = mix(startPoint, cp1, t: t)
            let newCP2 = mix(cp1, cp2, t: t)
            firstLine.controlPoints[0] = newCP1
            firstLine.controlPoints.append(newCP2)
        }
        
        // Calculate new control points for second line
        if degree >= 2 {
            let cpLast = controlPoints.last!
            let newCPLast = mix(cpLast, endPoint, t: t)
            secondLine.controlPoints.insert(newCPLast, at: 0)
        }
        
        if degree == 3 {
            let cp1 = controlPoints[0]
            let cp2 = controlPoints[1]
            let newCP2 = mix(cp2, endPoint, t: t)
            secondLine.controlPoints.insert(newCP2, at: 0)
        }
        
        return (firstLine, secondLine)
    }

    func subdivide(accuracy: Float) -> [Line] {
        var segments: [Line] = [self]
        var i = 0
        while i < segments.count {
            let segment = segments[i]
            let approxLength = Float(segment.length())
            if approxLength > accuracy {
                let (firstHalf, secondHalf) = segment.subdivide(at: 0.5)
                segments.remove(at: i)
                segments.insert(secondHalf, at: i)
                segments.insert(firstHalf, at: i)
            } else {
                i += 1
            }
        }
        return segments
    }

    func closestTFromPoint(_ point: SIMD3<Float>, samples: Int = 100) -> Float {
        // Fast path for straight lines (Degree 1)
        if degree == 1 {
            let lineVec = endPoint - startPoint
            let lenSq = simd_length_squared(lineVec)
            
            // Check for zero-length line to avoid division by zero
            if lenSq < Float.ulpOfOne { return 0.0 }
            
            let pointVec = point - startPoint
            
            // Project point onto line (dot product) and normalize
            let t = simd_dot(pointVec, lineVec) / lenSq
            
            // Clamp t to segment [0, 1]
            return max(0.0, min(1.0, t))
        }

        var closestT: Float = 0.0
        var closestDistanceSquared: Float = Float.greatestFiniteMagnitude
        
        for i in 0...samples {
            let t = Float(i) / Float(samples)
            let curvePoint = interpolate(t: t)
            let diff = curvePoint - point
            let distanceSquared = simd_length_squared(diff)
            
            if distanceSquared < closestDistanceSquared {
                closestDistanceSquared = distanceSquared
                closestT = t
            }
        }
        
        return closestT
    }

    func colorAtT(_ t: Float) -> SIMD4<Float> {
        let cStart = colorStart
        let cEnd = colorEnd
        return mix(cStart, cEnd, t: t)
    }
}

extension Line: Equatable {
    static func == (lhs: Line, rhs: Line) -> Bool {
        simd_length(lhs.startPoint - rhs.startPoint) < CSG_EPSILON &&
        simd_length(lhs.endPoint - rhs.endPoint) < CSG_EPSILON
    }
}

extension Line: Hashable {
    func hash(into hasher: inout Hasher) {
        let scale = 1.0 / CSG_EPSILON
        hasher.combine(Int(startPoint.x * scale))
        hasher.combine(Int(startPoint.y * scale))
        hasher.combine(Int(startPoint.z * scale))
        hasher.combine(Int(endPoint.x * scale))
        hasher.combine(Int(endPoint.y * scale))
        hasher.combine(Int(endPoint.z * scale))
    }
}
