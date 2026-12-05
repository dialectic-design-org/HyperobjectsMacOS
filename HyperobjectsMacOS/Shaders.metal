//
//  Shaders.metal
//  HyperobjectsMacOS
//
//  Created by Erwin Hoogerwoord on 02/01/2025.
//

#include <metal_stdlib>
#include "definitions.h"

using namespace metal;


constant uint SIMD_WIDTH = 32;
constant uint TG_ATOMICS_SIZE = 64; // Local bins for threadgroup accumulation
constant float W_NEAR_CLIP = 1e-5f;

constant bool EMIT_JOIN_DISK = false;
constant uint MAX_TESSELLATION_STEPS = 256u;

struct SegAlloc {
    atomic_uint next;
    uint capacity;
};


// Fast math helpers
[[clang::always_inline]]
inline float2 fastProjectToScreen(float4 clipPos, float2 viewSize) {
    float inv_w = fast::divide(1.0f, clipPos.w);
    float2 ndc = clamp(clipPos.xy * inv_w, -1.0f, 1.0f);
    return (ndc * 0.5f + 0.5f) * viewSize;
}

[[clang::always_inline]]
inline bool lineIntersectsBox(float2 p0, float2 p1, float2 boxMin, float2 boxMax, float radius) {
    float2 expandedMin = boxMin - radius;
    float2 expandedMax = boxMax + radius;

    float2 lineMin = min(p0, p1);
    float2 lineMax = max(p0, p1);

    bool2 noOverlap = (lineMax < expandedMin) | (lineMin > expandedMax);
    return !any(noOverlap);
}

[[clang::always_inline]]
inline void binRange(float2 mn, float2 mx, float2 viewPx,
                     thread uint& bx0, thread uint& by0,
                     thread uint& bx1, thread uint& by1) {
    const float eps = 1e-4f;

    // pixel inclusive rect
    int px0 = max(0, (int)floor(mn.x));
    int py0 = max(0, (int)floor(mn.y));
    int px1 = min((int)viewPx.x - 1, (int)floor(mx.x - eps));
    int py1 = min((int)viewPx.y - 1, (int)floor(mx.y - eps));

    if (px1 < px0 || py1 < py0) { bx0=1; bx1=0; by0=1; by1=0; return; } // empty

    bx0 = (uint)(px0) >> BIN_POW;
    by0 = (uint)(py0) >> BIN_POW;
    bx1 = (uint)(px1) >> BIN_POW;
    by1 = (uint)(py1) >> BIN_POW;
}

[[clang::always_inline]]
inline void pushSegmentToBin(uint bin,
                             uint outIdx,
                             uint perBinCapacity,
                             device atomic_uint* binCounts,
                             device uint* binOffsets,
                             device uint* binList) {
    const uint pos = atomic_fetch_add_explicit(&binCounts[bin], 1u, memory_order_relaxed);
    if (pos < perBinCapacity) {
        binList[binOffsets[bin] + pos] = outIdx;
    }
}

// ---------------------------------------------------------------------------------
// Liang-Barsky helper function for clipping one boundary (e.g., x > -w)
// This is a core component of the line clipping algorithm.
// ---------------------------------------------------------------------------------
[[clang::always_inline]]
inline bool clipLine1D(float p, float q, thread float& t_min, thread float& t_max) {
    // p: numerator, q: denominator for the parametric intersection t = p/q
    if (fabs(p) < 1e-12f) { // Line is parallel to the boundary
        // If it's outside, the whole line is outside, so we reject it.
        if (q < 0.0f) return false;
    } else {
        float t = q / p;
        if (p < 0.0f) { // Line enters the clip region
            if (t > t_max) return false; // Enters after it has already left
            t_min = max(t_min, t);
        } else { // Line leaves the clip region
            if (t < t_min) return false; // Leaves before it has entered
            t_max = min(t_max, t);
        }
    }
    return (t_min <= t_max + 1e-9f); // If t_min >= t_max, the line is fully clipped
}


// ---------------------------------------------------------------------------------
// Per-endpoint values of a segment that are interpolated when the segment is clipped or
// cut into pieces, so a clipped end keeps the value of the point it was moved to.
// ---------------------------------------------------------------------------------
struct SegEndAttributes {
    float4 color;
    float  halfWidthPx;
    float  distance;      // planar view depth / far distance (camera-distance colouring)
};

[[clang::always_inline]]
inline SegEndAttributes mixAttributes(SegEndAttributes a, SegEndAttributes b, float t) {
    SegEndAttributes r;
    r.color       = mix(a.color, b.color, t);
    r.halfWidthPx = mix(a.halfWidthPx, b.halfWidthPx, t);
    r.distance    = mix(a.distance, b.distance, t);
    return r;
}

// Planar view depth of a world point (distance from the camera along its viewing direction;
// the view matrix looks down -Z) times 1 / far distance. Depth is affine in the world position,
// so it can be interpolated exactly with the clip-space parameters used for clipping.
[[clang::always_inline]]
inline float normalizedViewDepth(float4x4 V, float4 pWorld, float invFarDistance) {
    return -(V * pWorld).z * invFarDistance;
}

[[clang::always_inline]]
inline float invFarDistance(LineColorParams params) {
    return 1.0f / max(params.farDistance, 1e-4f);
}

// Writes the per-end values of an emitted screen-space segment. In camera-distance mode the
// colour slots carry the line's near and far colours unchanged (the blend is per pixel);
// otherwise the colours of the (clipped or tessellated) ends.
[[clang::always_inline]]
inline void writeSegEnds(device LinearSegScreenSpace& o, SegEndAttributes a0, SegEndAttributes a1,
                         LineColorParams params, float4 nearColor, float4 farColor) {
    const bool distanceMode = params.mode == LINE_COLOR_MODE_CAMERA_DISTANCE;
    o.halfWidthStartPx = a0.halfWidthPx;
    o.halfWidthEndPx   = a1.halfWidthPx;
    o.colorStartCenter = distanceMode ? nearColor : a0.color;
    o.colorEndCenter   = distanceMode ? farColor  : a1.color;
    o.colorParams      = params;
    o.distance0        = a0.distance;
    o.distance1        = a1.distance;
}

// Moves an end that lies behind the near plane onto it, together with its attributes.
// Returns false when both ends are behind the near plane (nothing to draw).
[[clang::always_inline]]
inline bool clipToNearPlane(thread float4& c0, thread float4& c1,
                            thread SegEndAttributes& a0, thread SegEndAttributes& a1) {
    const float4 o0 = c0, o1 = c1;
    const SegEndAttributes oa0 = a0, oa1 = a1;
    if (o0.w < W_NEAR_CLIP && o1.w < W_NEAR_CLIP) return false;
    if (o0.w < W_NEAR_CLIP) {
        const float t = (W_NEAR_CLIP - o0.w) / (o1.w - o0.w);
        c0 = mix(o0, o1, t);
        a0 = mixAttributes(oa0, oa1, t);
    }
    if (o1.w < W_NEAR_CLIP) {
        const float t = (W_NEAR_CLIP - o1.w) / (o0.w - o1.w);
        c1 = mix(o1, o0, t);
        a1 = mixAttributes(oa1, oa0, t);
    }
    return true;
}

// ---------------------------------------------------------------------------------
// Full Liang-Barsky clipping in 4D homogeneous coordinates
// Rejects lines fully outside the view frustum and clips lines that are partially inside.
// The attributes of a moved end are interpolated with the same parameter.
// ---------------------------------------------------------------------------------
[[clang::always_inline]]
bool liangBarskyClip(thread float4& p0c, thread float4& p1c,
                     thread SegEndAttributes& a0, thread SegEndAttributes& a1,
                     float2 rad_ndc) {
    float t_min = 0.0f;
    float t_max = 1.0f;
    float4 dp = p1c - p0c;

    // Expand boundaries to account for line width
    float2 expand = 1.0f + rad_ndc;

    // Right plane: x <= w * expand.x
    if (!clipLine1D(dp.x - dp.w * expand.x, p0c.w * expand.x - p0c.x, t_min, t_max)) return false;

    // Left plane: x >= -w * expand.x
    if (!clipLine1D(-dp.x - dp.w * expand.x, p0c.w * expand.x + p0c.x, t_min, t_max)) return false; // CORRECTED

    // Top plane: y <= w * expand.y
    if (!clipLine1D(dp.y - dp.w * expand.y, p0c.w * expand.y - p0c.y, t_min, t_max)) return false;

    // Bottom plane: y >= -w * expand.y
    if (!clipLine1D(-dp.y - dp.w * expand.y, p0c.w * expand.y + p0c.y, t_min, t_max)) return false; // CORRECTED

    // If clipping occurred, update the endpoints (both from the unclipped start)
    const SegEndAttributes oa0 = a0, oa1 = a1;
    if (t_max < 1.0f) {
        p1c = p0c + dp * t_max;
        a1 = mixAttributes(oa0, oa1, t_max);
    }
    if (t_min > 0.0f) {
        p0c = p0c + dp * t_min;
        a0 = mixAttributes(oa0, oa1, t_min);
    }

    return true; // Line is visible
}


[[clang::always_inline]]
inline float4 evalBezierH(float4 p0, float4 p1, float4 p2, float t) {
    float4 a = mix(p0, p1, t);
    float4 b = mix(p1, p2, t);
    return mix(a, b, t);
}

[[clang::always_inline]]
inline float4 evalBezierH(float4 p0, float4 p1, float4 p2, float4 p3, float t) {
    float4 a = mix(p0, p1, t);
    float4 b = mix(p1, p2, t);
    float4 c = mix(p2, p3, t);
    float4 d = mix(a, b, t);
    float4 e = mix(b, c, t);
    return mix(d, e, t);
}

struct FD3 {
    float4 P;
    float4 d1;
    float4 d2;
    float4 d3;
};

[[clang::always_inline]]
inline void cubicPolyFromCtrl(
                              float4 p0,
                              float4 p1,
                              float4 p2,
                              float4 p3,
                              thread float4 &A,
                              thread float4 &B,
                              thread float4 &C,
                              thread float4 &D
                              ) {
    A = -p0 * 3.0f * p1 - 3.0f * p2 + p3;
    B = 3.0f * p0 - 6.0f * p1 + 3.0f * p2;
    C = -3.0f * p0 + 3.0f * p1;
    D = p0;
}

[[clang::always_inline]]
inline FD3 cubicFDInit(float4 p0,
                       float4 p1,
                       float4 p2,
                       float4 p3,
                       float dt) {
    float4 A,B,C,D;
    cubicPolyFromCtrl(p0, p1, p2, p3, A, B, C, D);
    float dt2 = dt * dt;
    float dt3 = dt2 * dt;
    FD3 fd;
    fd.P = D;
    fd.d1 = C * dt + B * dt2 + A * dt3;
    fd.d2 = 2.0f * B * dt2 + 6.0f * A * dt3;
    fd.d3 = 6.0f * A * dt3;
    return fd;
}

[[clang::always_inline]]
inline void cubicFDStep(thread FD3 & fd) {
    fd.P += fd.d1;
    fd.d1 += fd.d2;
    fd.d2 += fd.d3;
}

[[clang::always_inline]]
inline float2 clipToScreen(float4 Pc, float2 view) {
    float inv_w = fast::divide(1.0f, Pc.w);
    float2 ndc = clamp(Pc.xy * inv_w, -1.0f, 1.0f);
    return (ndc * 0.5f + 0.5f) * view;
}

// ---------------------------------------------------------------------------------
// Flat line ends (LINE_CAP_FLAT_*). A flat end cuts away the half disc beyond the end that a
// round end would cover: every piece of the line is cut there, not only the last one, because
// the round joints between a curve's pieces reach past the end when the pieces are shorter
// than the half width. Such a joint a distance l before the end reaches at most
// sqrt(halfWidth^2 - l^2) from the end point beyond it, so the cut needs to reach no further
// than the widest half width plus anti-aliasing.
// ---------------------------------------------------------------------------------
struct FlatEnds {
    float4 start;    // xy: end point (px), zw: unit direction away from the line
    float4 end;
    float2 radius;   // 0: nothing to cut at that end
    bool   valid;    // false: a flat end with no direction (the line is a point on screen)
};

// Screen position of a clip-space point, not clamped to the view (unlike clipToScreen): a flat
// end just outside the view keeps its place. Only for points in front of the camera.
[[clang::always_inline]]
inline float2 clipToScreenUnclamped(float4 Pc, float2 view) {
    return (Pc.xy / Pc.w * 0.5f + 0.5f) * view;
}

// Unit screen direction in which a line or Bezier curve leaves clip-space point a (in front of
// the camera) towards its next control point b: the tangent at a. Perspective keeps tangents
// tangent; d(xy / w) along a -> b is proportional to b.xy * a.w - a.xy * b.w (also when b is
// behind the camera). Zero when b projects onto a.
[[clang::always_inline]]
inline float2 screenTangent(float4 a, float4 b, float2 view) {
    const float2 d = (b.xy * a.w - a.xy * b.w) * (0.5f * view);
    const float len = length(d);
    // Screen speed (px per unit of the parameter) is len / a.w^2.
    return (len > 1e-3f * a.w * a.w) ? d / len : float2(0.0f);
}

// The end at clip-space point e, with the next control points into the line in order (the
// first that does not project onto e gives the direction). Nothing to cut when the end is
// behind the near plane or outside the view expanded by rad_ndc: its whole cut region is then
// off screen too (rad_ndc covers at least the cut radius).
[[clang::always_inline]]
inline void makeFlatEnd(float4 e, float4 in0, float4 in1, float4 in2, float cutRadius,
                        float2 view, float2 rad_ndc,
                        thread float4& endOut, thread float& radiusOut, thread bool& valid) {
    endOut = float4(0.0f);
    radiusOut = 0.0f;
    if (e.w <= W_NEAR_CLIP || any(abs(e.xy) > e.w * (1.0f + rad_ndc))) return;
    float2 t = screenTangent(e, in0, view);
    if (all(t == 0.0f)) t = screenTangent(e, in1, view);
    if (all(t == 0.0f)) t = screenTangent(e, in2, view);
    if (all(t == 0.0f)) { valid = false; return; }
    endOut = float4(clipToScreenUnclamped(e, view), -t);
    radiusOut = cutRadius;
}

// Both flat ends of a line from its clip-space control points (first, then the next ones into
// the line from the start; last, then the next ones from the end).
[[clang::always_inline]]
inline FlatEnds makeFlatEnds(uint capFlags, float cutRadius, float2 view, float2 rad_ndc,
                             float4 first, float4 s1, float4 s2, float4 s3,
                             float4 last, float4 e1, float4 e2, float4 e3) {
    FlatEnds f;
    f.start = float4(0.0f);
    f.end = float4(0.0f);
    f.valid = true;
    float startRadius = 0.0f, endRadius = 0.0f;
    if ((capFlags & LINE_CAP_FLAT_START) != 0u) {
        makeFlatEnd(first, s1, s2, s3, cutRadius, view, rad_ndc, f.start, startRadius, f.valid);
    }
    if ((capFlags & LINE_CAP_FLAT_END) != 0u) {
        makeFlatEnd(last, e1, e2, e3, cutRadius, view, rad_ndc, f.end, endRadius, f.valid);
    }
    f.radius = float2(startRadius, endRadius);
    return f;
}

[[clang::always_inline]]
inline void writeFlatEnds(device LinearSegScreenSpace& o, FlatEnds f) {
    o.flatStart = f.start;
    o.flatEnd = f.end;
    o.flatEndRadius = f.radius;
}

// Coverage of p by the line side of a flat end: 1 inside, 0 beyond, 0.5 exactly on the line
// through the end point (anti-aliased over +-aa, like the sides at the half width). Only
// within `radius` of the end point; elsewhere, and with radius 0, 1.
[[clang::always_inline]]
inline float flatEndCoverage(float2 p, float4 end, float radius, float aa) {
    if (radius <= 0.0f) return 1.0f;
    const float2 d = p - end.xy;
    if (dot(d, d) > radius * radius) return 1.0f;
    return smoothstep(aa, -aa, dot(d, end.zw));
}

// True when no sample within `spread` of p can be covered next to this flat end: p is beyond
// it by more than the anti-aliasing plus spread, and that far inside the cut region.
[[clang::always_inline]]
inline bool isPastFlatEnd(float2 p, float4 end, float radius, float aa, float spread) {
    if (radius <= 0.0f) return false;
    const float2 d = p - end.xy;
    return dot(d, end.zw) > aa + spread && length(d) + spread <= radius;
}

[[clang::always_inline]]
inline uint estimateN_quadratic(float4 p0c, float4 p1c, float4 p2c, float2 view, float tolPx) {
    float2 s0 = clipToScreen(p0c, view);
    float2 s1 = clipToScreen(evalBezierH(p0c, p1c, p2c, 0.5f), view);
    float2 s2 = clipToScreen(p2c, view);
    float2 mid = 0.5f * (s0 + s2);
    float dev = length(s1 - mid);
    uint N = (uint)ceil(sqrt(max(dev, 0.0f) / max(tolPx, 1e-6f)));
    return clamp(N, 4u, 128u);
}

[[clang::always_inline]]
inline uint estimateN_cubic(float4 p0c, float4 p1c, float4 p2c, float4 p3c, float2 view, float tolPx) {
    float2 s0 = clipToScreen(p0c, view);
    float2 s33 = clipToScreen(evalBezierH(p0c, p1c, p2c, p3c, 1.0f / 3.0f), view);
    float2 s66 = clipToScreen(evalBezierH(p0c, p1c, p2c, p3c, 2.0f / 3.0f), view);
    float2 s1 = clipToScreen(p3c, view);
    float dev1 = length(s33 - (2.0f * s0 + s1) / 3.0f);
    float dev2 = length(s66 - (s0 + 2.0f * s1) / 3.0f);
    float dev = max(dev1, dev2);
    uint N = (uint)ceil(sqrt(max(dev, 0.0f) / max(tolPx, 1e-6f)));
    return clamp(N, 4u, 128u);
}

[[clang::always_inline]]
static inline bool isInsideClipNoExpand(float4 pc) {
    if (pc.w <= W_NEAR_CLIP) return false;
    return (-pc.w <= pc.x && pc.x <= pc.w) &&
           (-pc.w <= pc.y && pc.y <= pc.w);
}


inline void emitJoinDisk(float2 centerSS, float rad, float2 view,
                         device LinearSegScreenSpace* outSegs,
                         device SegAlloc* alloc,
                         device atomic_uint* binCounts,
                         device uint* binOffsets,
                         device uint* binList) {
    const uint BIN_COLS = (uint)((view.x + BIN_SIZE - 1) / BIN_SIZE);
    const float2 binSizeVec = float2(BIN_SIZE);

    uint outIdx = atomic_fetch_add_explicit(&alloc->next, 1u, memory_order_relaxed);
    if (outIdx >= alloc->capacity) return;

    float2 mn = floor(centerSS - rad);
    float2 mx = ceil (centerSS + rad);

    outSegs[outIdx].p0_ss = centerSS; // degenerate: disk
    outSegs[outIdx].p1_ss = centerSS; // degenerate: disk
    outSegs[outIdx].halfWidthStartPx = rad; // NOTE: use S.halfWidthPx
    outSegs[outIdx].halfWidthEndPx = rad; // NOTE: use S.halfWidthPx
    outSegs[outIdx].aaPx = 0.0f; // NOTE: AA handled by the main shader band
    outSegs[outIdx].bboxMinSS = mn;
    outSegs[outIdx].bboxMaxSS = mx;
    outSegs[outIdx].flatEndRadius = float2(0.0f);   // a joint: nothing cut

    uint bx0,by0,bx1,by1; binRange(mn, mx, view, bx0,by0,bx1,by1);
    for (uint by = by0; by <= by1; ++by)
    for (uint bx = bx0; bx <= bx1; ++bx) {
        float2 binMin = float2(bx, by) * binSizeVec;
        float2 binMax = binMin + binSizeVec;
        if (!lineIntersectsBox(centerSS, centerSS, binMin, binMax, rad)) continue;
        uint bin = by * BIN_COLS + bx;
        pushSegmentToBin(bin, outIdx, alloc->capacity, binCounts, binOffsets, binList);
    }
}

static inline bool rectIntersectsSegmentLB(
                                           float2 p0,
                                           float2 d,
                                           float inv_dx,
                                           float inv_dy,
                                           float x0,
                                           float y0,
                                           float x1,
                                           float y1
                                           ) {
    float t0 = 0.0f;
    float t1 = 1.0f;

    // Left:  x >= x0
    {
        const float p = d.x;
        const float q = x0 - p0.x;
        if (p == 0.0f) { if (p0.x < x0) return false; }
        else {
            const float t = q * inv_dx; // q/p
            if (p > 0.0f) { if (t > t1) return false; t0 = max(t0, t); }
            else          { if (t < t0) return false; t1 = min(t1, t); }
        }
    }
    // Right: x <= x1
    {
        const float p = d.x;
        const float q = x1 - p0.x;
        if (p == 0.0f) { if (p0.x > x1) return false; }
        else {
            const float t = q * inv_dx;
            if (p < 0.0f) { if (t > t1) return false; t0 = max(t0, t); }
            else          { if (t < t0) return false; t1 = min(t1, t); }
        }
    }
    // Bottom: y >= y0
    {
        const float p = d.y;
        const float q = y0 - p0.y;
        if (p == 0.0f) { if (p0.y < y0) return false; }
        else {
            const float t = q * inv_dy;
            if (p > 0.0f) { if (t > t1) return false; t0 = max(t0, t); }
            else          { if (t < t0) return false; t1 = min(t1, t); }
        }
    }
    // Top: y <= y1
    {
        const float p = d.y;
        const float q = y1 - p0.y;
        if (p == 0.0f) { if (p0.y > y1) return false; }
        else {
            const float t = q * inv_dy;
            if (p < 0.0f) { if (t > t1) return false; t0 = max(t0, t); }
            else          { if (t < t0) return false; t1 = min(t1, t); }
        }
    }
    return t0 <= t1;
}

static inline bool diskIntersectsAABB(float2 c, float r, float x0, float y0, float x1, float y1)
{
    // Closest point on AABB to center
    const float cx = clamp(c.x, x0, x1);
    const float cy = clamp(c.y, y0, y1);
    const float dx = c.x - cx;
    const float dy = c.y - cy;
    return (dx*dx + dy*dy) <= (r*r);
}

inline float bellRemapPower(float u, float k) {
    float s = smoothstep(0.0, 1.0, u);
    s = pow(s, k);
    return s * 2.0 - 1.0;
}

inline uint hashCombine(uint a, uint b) {
    a ^= b + 0x9e3779b9u + (a<<6) + (a>>b);
    return a;
}

inline uint hashStep(uint x) {
    x ^= x >> 17;
    x *= 0xed5ad4bbu;
    x ^= x >> 11;
    x *= 0xac4c1b51u;
    x ^= x >> 15;
    x *= 0x31848babu;
    x ^= x >> 14;
    return x;
}

inline float hash2D_uint(uint2 p, uint seed) {
    uint h = hashCombine(p.x * 0x85ebca6bu ^ p.y * 0xc2b2ae35u, seed);
    h = hashStep(h);
    return (float(h) / 4294967295.0f); // [0,1]
}
inline float2 rand2_uint(uint2 p, uint seed) {
    return float2(hash2D_uint(p, seed),
                  hash2D_uint(p ^ uint2(0x68e31d4u, 0x27d4eb2du), seed ^ 0x165667b1u));
}



uint hash3(uint x, uint y, uint p) {
    uint h = x * 73856093u ^ y * 19349663u ^ p * 83492791u;
    // Optional avalanching
    h ^= h >> 13;
    h *= 0x5bd1e995u;
    h ^= h >> 15;
    return h;
}

[[clang::always_inline]]
inline float bandBoxCoverage(float p, float center, float halfExtent, float aa) {
    float d = halfExtent - abs(p - center);
    return saturate(d / max(aa, 1e-6f) + 0.5f);
}

[[clang::always_inline]]
inline float shapeBandCoverage(float coverage, uint mode) {
    if (mode == 1u) {
        return coverage * coverage * (3.0f - 2.0f * coverage);
    }
    if (mode == 2u) {
        return coverage * coverage * coverage * (coverage * (coverage * 6.0f - 15.0f) + 10.0f);
    }
    return coverage;
}

[[clang::always_inline]]
inline float4 evalBandFieldBand(const device BandFieldBand& b, float2 ndc, thread float& dispersionPx, thread float& rainbowBrightness) {
    dispersionPx = 0.0f;
    rainbowBrightness = 0.0f;
    bool vertical = (b.axis == 0u);
    float across = vertical ? ndc.x : ndc.y;
    float along = vertical ? ndc.y : ndc.x;
    float covA = shapeBandCoverage(bandBoxCoverage(across, b.center, b.halfWidth, b.featherW), b.featherWMode);
    float covL = shapeBandCoverage(bandBoxCoverage(along, b.centerL, b.halfLength, b.featherL), b.featherLMode);
    float cov = covA * covL;
    if (cov <= 0.0f) return float4(0.0f);

    float t = (b.gradMode == 0u)
        ? saturate((across - (b.center - b.halfWidth)) / max(2.0f * b.halfWidth, 1e-6f))
        : saturate((along - (b.centerL - b.halfLength)) / max(2.0f * b.halfLength, 1e-6f));
    float4 color = mix(b.colorStart, b.colorEnd, t);
    float a = color.a * b.alpha * cov;
    dispersionPx = b.dispersionPx * a;
    rainbowBrightness = b.rainbowBrightness * a;
    return float4(color.rgb * a, a);
}

[[clang::always_inline]]
inline float4 evalBandField(float2 ndc, const device BandFieldBand* bands, constant BandFieldUniforms& u) {
    if (u.enabled == 0u || u.bandCount == 0u) return float4(0.0f);
    float4 acc = float4(0.5f, 0.5f, 0.0f, 0.0f);
    float dispersionAcc = 0.0f;
    float brightnessAcc = 0.0f;
    for (uint i = 0; i < u.bandCount; ++i) {
        float dispersionPx = 0.0f;
        float rainbowBrightness = 0.0f;
        float4 s = evalBandFieldBand(bands[i], ndc, dispersionPx, rainbowBrightness);
        dispersionAcc = dispersionPx + dispersionAcc * (1.0f - s.a);
        brightnessAcc = rainbowBrightness + brightnessAcc * (1.0f - s.a);
        acc = s + acc * (1.0f - s.a);
    }
    return float4(acc.rg, brightnessAcc, dispersionAcc);
}

kernel void renderBandField(
    texture2d<half, access::write>          outTex          [[texture(0)]],
    device const BandFieldBand*             bands           [[buffer(0)]],
    constant BandFieldUniforms&             u               [[buffer(1)]],
    uint2                                   gid             [[thread_position_in_grid]]
) {
    uint W = outTex.get_width();
    uint H = outTex.get_height();
    if (gid.x >= W || gid.y >= H) return;

    float2 uv = (float2(gid) + 0.5f) / float2(W, H);
    float2 ndc = uv * 2.0f - 1.0f;
    ndc.y = -ndc.y;
    float4 field = evalBandField(ndc, bands, u);

    if (u.previewMode != 0u && u.enabled != 0u) {
        float maxOffset = max(max(abs(u.xAmplitudePx), abs(u.yAmplitudePx)), 1.0f);
        float dx = (field.r - 0.5f) * u.xAmplitudePx;
        float dy = (field.g - 0.5f) * u.yAmplitudePx;
        field = float4(0.5f + dx / (2.0f * maxOffset),
                       0.5f + dy / (2.0f * maxOffset),
                       field.b,
                       1.0f);
    }

    outTex.write(half4(field), gid);
}











kernel void transformAndBinLinear(
    device const LinearSeg3D*               inSegs          [[buffer(0)]],
    constant float4x4&                      MVP             [[buffer(1)]],
    constant Uniforms&                      U               [[buffer(2)]],
    device LinearSegScreenSpace*            outSegs         [[buffer(3)]],
    device atomic_uint*                     binCounts       [[buffer(4)]],
    device uint*                            binOffsets      [[buffer(5)]],
    device uint*                            binList         [[buffer(6)]],
    constant uint&                          segCount        [[buffer(7)]],
    device SegAlloc*                        alloc           [[buffer(8)]],
    device float4*                          randomValues    [[buffer(9)]],
    constant float4x4&                      V               [[buffer(10)]],
    uint                                    gid             [[thread_position_in_grid]]
) {
    if (gid >= segCount) return;

    const LinearSeg3D S = inSegs[gid];

    if (length((S.p1_world - S.p0_world).xyz) < 1e-12f) return;

    // Project endpoints into clip space
    float4 p0c = MVP * S.p0_world;
    float4 p1c = MVP * S.p1_world;
    const float4 lineStartClip = p0c, lineEndClip = p1c;

    // Colour, width and camera distance of each end; clipping moves them along with the ends.
    const float invFar = invFarDistance(S.colorParams);
    SegEndAttributes a0 = { S.colorStartCenter, S.halfWidthStartPx, normalizedViewDepth(V, S.p0_world, invFar) };
    SegEndAttributes a1 = { S.colorEndCenter,   S.halfWidthEndPx,   normalizedViewDepth(V, S.p1_world, invFar) };

    if (!clipToNearPlane(p0c, p1c, a0, a1)) return;

    float radMax = max(S.halfWidthStartPx, S.halfWidthEndPx) + U.antiAliasPx + max(U.bandFieldMaxOffsetPx, 0.0f);
    float2 view = float2(U.viewWidth, U.viewHeight);
    float2 rad_ndc = radMax * 2.0 / view;

    // Flat ends, from the line's own (unclipped) ends. A flat-ended line seen end-on is a point
    // on screen with no direction to cut square to: nothing is drawn (a round one is a dot).
    const FlatEnds flatEnds = makeFlatEnds(S.capFlags, max(S.halfWidthStartPx, S.halfWidthEndPx) + U.antiAliasPx,
                                           view, rad_ndc,
                                           lineStartClip, lineEndClip, lineEndClip, lineEndClip,
                                           lineEndClip, lineStartClip, lineStartClip, lineStartClip);
    if (!flatEnds.valid) return;

    if (!liangBarskyClip(p0c, p1c, a0, a1, rad_ndc)) {
        return;
    }

    const float4 randomVec = randomValues[gid % 1000];

    // TODO: SAVING THIS FOR LATER FUN!
//    float2 p0ss = clipToScreen(p0c + randomVec * 0.1, view);
//    float2 p1ss = clipToScreen(p1c + randomVec * 0.1, view);
    float2 p0ss = clipToScreen(p0c, view);
    float2 p1ss = clipToScreen(p1c, view);

    // Expanded bbox
    float2 mn = floor(min(p0ss, p1ss) - radMax);
    float2 mx = ceil (max(p0ss, p1ss) + radMax);


    bool2 outside_min = mx < 0.0f;
    bool2 outside_max = mn >= view;
    if(any(outside_min) || any(outside_max)) return;

    const float2 d = p1ss - p0ss;
    const float line_len_sq = dot(d, d);

    // Bin grid
    const uint BIN_COLS = (uint)((view.x + BIN_SIZE - 1) / BIN_SIZE);
    const uint BIN_ROWS = (uint)((view.y + BIN_SIZE - 1) / BIN_SIZE);

    // --- Single-emit state ---
    bool emitted = false;
    uint outIdx = 0;



    auto emitOnce = [&](){
        if (emitted) return;
        const uint idx = atomic_fetch_add_explicit(&alloc->next, 1u, memory_order_relaxed);
        if (idx >= alloc->capacity) return;
        outIdx = idx;

        outSegs[idx].p0_ss = p0ss;
        outSegs[idx].p1_ss = p1ss;
        writeSegEnds(outSegs[idx], a0, a1, S.colorParams, S.colorStartCenter, S.colorEndCenter);
        outSegs[idx].aaPx = U.antiAliasPx;
        outSegs[outIdx].noiseFloor = S.noiseFloor;
        outSegs[idx].bboxMinSS = mn;
        outSegs[idx].bboxMaxSS = mx;
        outSegs[idx].z0_clip = p0c.z; outSegs[idx].w0_clip = p0c.w;
        outSegs[idx].z1_clip = p1c.z; outSegs[idx].w1_clip = p1c.w;
        outSegs[idx].pathID  = S.pathID;
        outSegs[idx].segIndex = 0;
        outSegs[idx].totalSegs = 1;
        writeFlatEnds(outSegs[idx], flatEnds);

        emitted = true;
    };

    auto pushToBin = [&](uint bx, uint by){
        const uint bin = by * BIN_COLS + bx;
        pushSegmentToBin(bin, outIdx, alloc->capacity, binCounts, binOffsets, binList);
    };

    // -------------------------------
    // SIMPLE GRID SCAN APPROACH
    // -------------------------------

    // Calculate bin bounds from the expanded bbox
    uint bx0, by0, bx1, by1;
    binRange(mn, mx, view, bx0, by0, bx1, by1);

    // Handle degenerate case (point/disk)
    if (line_len_sq <= 1e-9f) {
        for (uint by = by0; by <= by1; ++by)
        for (uint bx = bx0; bx <= bx1; ++bx) {
            // Test if bin intersects with disk at p0ss
            const float x0 = float(bx * BIN_SIZE);
            const float y0 = float(by * BIN_SIZE);
            const float x1 = x0 + BIN_SIZE;
            const float y1 = y0 + BIN_SIZE;

            if (diskIntersectsAABB(p0ss, radMax, x0, y0, x1, y1)) {
                emitOnce();
                if (!emitted) return;
                pushToBin(bx, by);
            }
        }
        return;
    }

    for (uint by = by0; by <= by1; ++by)
    for (uint bx = bx0; bx <= bx1; ++bx) {
        // Bin AABB
        const float x0 = float(bx * BIN_SIZE);
        const float y0 = float(by * BIN_SIZE);
        const float x1 = x0 + BIN_SIZE;
        const float y1 = y0 + BIN_SIZE;

        // Test if this bin intersects with the rounded line (body + caps)
        bool intersects = false;

        // 1. Check body intersection (segment vs expanded AABB)
        const float eps = 1e-12f;
        const float inv_dx = (fabs(d.x) > eps) ? fast::divide(1.0f, d.x) : (d.x >= 0.0f ? INFINITY : -INFINITY);
        const float inv_dy = (fabs(d.y) > eps) ? fast::divide(1.0f, d.y) : (d.y >= 0.0f ? INFINITY : -INFINITY);

        if (rectIntersectsSegmentLB(p0ss, d, inv_dx, inv_dy, x0 - radMax, y0 - radMax, x1 + radMax, y1 + radMax)) {
            intersects = true;
        }

        // 2. If body doesn't intersect, check cap intersections
        if (!intersects) {
            // Start cap
            if (diskIntersectsAABB(p0ss, radMax, x0, y0, x1, y1)) {
                intersects = true;
            }
            // End cap
            else if (diskIntersectsAABB(p1ss, radMax, x0, y0, x1, y1)) {
                intersects = true;
            }
        }

        if (intersects) {
            emitOnce();
            if (!emitted) return;
            pushToBin(bx, by);
        }
    }
};










constant float TOLERANCE_MIN = 0.1f;


kernel void transformAndBinQuadratic(
    device const QuadraticSeg3D*            curves          [[buffer(0)]],
    constant float4x4&                      MVP             [[buffer(1)]],
    constant Uniforms&                      U               [[buffer(2)]],
    device LinearSegScreenSpace*            outSegs         [[buffer(3)]],
    device atomic_uint*                     binCounts       [[buffer(4)]],
    device uint*                            binOffsets      [[buffer(5)]],
    device uint*                            binList         [[buffer(6)]],
    constant uint&                          curveCount      [[buffer(7)]],
    device SegAlloc*                        alloc           [[buffer(8)]],
    constant float4x4&                      V               [[buffer(10)]],
    uint                                    gid             [[thread_position_in_grid]]
                                     ) {
    if (gid >= curveCount) return;
    const QuadraticSeg3D S = curves[gid];

    float2 view = float2(U.viewWidth, U.viewHeight);
    float rad = max(S.halfWidthStartPx, S.halfWidthEndPx) + U.antiAliasPx + max(U.bandFieldMaxOffsetPx, 0.0f);

    // Control points to clips space
    float4 p0c = MVP * S.p0_world;
    float4 p1c = MVP * S.p1_world;
    float4 p2c = MVP * S.p2_world;

    if (p0c.w < W_NEAR_CLIP &&
        p1c.w < W_NEAR_CLIP &&
        p2c.w < W_NEAR_CLIP) return;

    const float tolPx = min(TOLERANCE_MIN, U.antiAliasPx * 0.75f);
    uint N = estimateN_quadratic(p0c, p1c, p2c, view, tolPx);


    float dt = 1.0f / float(N);

    float4 prevC = p0c;

    uint BIN_COLS = (uint)((view.x + BIN_SIZE - 1) / BIN_SIZE);

    const float2 rad_ndc = float2( (2.0f * rad) / max(view.x, 1.0f),
                                  (2.0f * rad) / max(view.y, 1.0f) );

    // Flat ends of the whole curve, given to every piece (see FlatEnds).
    const FlatEnds flatEnds = makeFlatEnds(S.capFlags, max(S.halfWidthStartPx, S.halfWidthEndPx) + U.antiAliasPx,
                                           view, rad_ndc,
                                           p0c, p1c, p2c, p2c,
                                           p2c, p1c, p0c, p0c);
    if (!flatEnds.valid) return;

    float t = 0.0f;

    // Camera distance of the control points; the curve's distance is their Bezier blend.
    const float invFar = invFarDistance(S.colorParams);
    const float d0 = normalizedViewDepth(V, S.p0_world, invFar);
    const float d1 = normalizedViewDepth(V, S.p1_world, invFar);
    const float d2 = normalizedViewDepth(V, S.p2_world, invFar);

    // Colour, width and camera distance at curve parameter t.
    auto attributesAt = [&](float tc) {
        const float u = 1.0f - tc;
        SegEndAttributes a;
        a.color       = mix(S.colorStartCenter, S.colorEndCenter, tc);
        a.halfWidthPx = mix(S.halfWidthStartPx, S.halfWidthEndPx, tc);
        a.distance    = u * u * d0 + 2.0f * u * tc * d1 + tc * tc * d2;
        return a;
    };
    SegEndAttributes prevA = attributesAt(0.0f);

    for (uint i = 0; i < N; i++) {
        float tn = min(1.0f, t + dt);
        float4 currC = evalBezierH(p0c, p1c, p2c, tn);
        SegEndAttributes currA = attributesAt(tn);

        float4 c0 = prevC;
        float4 c1 = currC;
        SegEndAttributes a0 = prevA;
        SegEndAttributes a1 = currA;

        // Stabilize before Liang-Barsky; a piece entirely behind the near plane is dropped
        bool visible = clipToNearPlane(c0, c1, a0, a1)
                    && liangBarskyClip(c0, c1, a0, a1, rad_ndc);

        if (visible) {

            bool inside0 = isInsideClipNoExpand(c0);
            bool inside1 = isInsideClipNoExpand(c1);
            if(!inside0 && inside1) {
                float4 tmp = c0;
                c0 = c1;
                c1 = tmp;
                SegEndAttributes tmpA = a0;
                a0 = a1;
                a1 = tmpA;
            }

            float2 s0 = clipToScreen(c0, view);
            float2 s1 = clipToScreen(c1, view);

            float2 mn = floor(min(s0, s1) - rad);
            float2 mx = ceil (max(s0, s1) + rad);

            bool2 outside_min = mx < 0.0f;
            bool2 outside_max = mn >= view;

            if(!(any(outside_min) || any(outside_max))) {
                uint outIdx = atomic_fetch_add_explicit(&alloc->next, 1u, memory_order_relaxed);
                if (outIdx < alloc->capacity) {
                    outSegs[outIdx].p0_ss = s0;
                    outSegs[outIdx].p1_ss = s1;
                    writeSegEnds(outSegs[outIdx], a0, a1, S.colorParams, S.colorStartCenter, S.colorEndCenter);
                    outSegs[outIdx].aaPx = U.antiAliasPx;
                    outSegs[outIdx].noiseFloor = S.noiseFloor;
                    outSegs[outIdx].bboxMinSS = mn;
                    outSegs[outIdx].bboxMaxSS = mx;

                    outSegs[outIdx].z0_clip = c0.z;
                    outSegs[outIdx].w0_clip = c0.w;
                    outSegs[outIdx].z1_clip = c1.z;
                    outSegs[outIdx].w1_clip = c1.w;

                    outSegs[outIdx].pathID = S.pathID;
                    outSegs[outIdx].segIndex = i;
                    outSegs[outIdx].totalSegs = N;
                    writeFlatEnds(outSegs[outIdx], flatEnds);

                    uint bx0, by0, bx1, by1;
                    binRange(mn, mx, view, bx0, by0, bx1, by1);

                    for (uint by = by0; by <= by1; ++by)
                    for (uint bx = bx0; bx <= bx1; ++bx) {
                        uint bin = by * BIN_COLS + bx;
                        pushSegmentToBin(bin, outIdx, alloc->capacity, binCounts, binOffsets, binList);
                    }
                }

                if ((i > 0 && i < N) && EMIT_JOIN_DISK) { // FIX: one micro‑disk per interior joint
                    float2 jointSS = s0; // the shared endpoint of this and previous segment after clipping
                    emitJoinDisk(jointSS, S.halfWidthEndPx, view, outSegs, alloc, binCounts, binOffsets, binList);
                }
            }
        }
        prevC = currC;
        prevA = currA;
        t = tn;
    }
}







kernel void transformAndBinCubic(
    device const CubicSeg3D*                curves          [[buffer(0)]],
    constant float4x4&                      MVP             [[buffer(1)]],
    constant Uniforms&                      U               [[buffer(2)]],
    device LinearSegScreenSpace*            outSegs         [[buffer(3)]],
    device atomic_uint*                     binCounts       [[buffer(4)]],
    device uint*                            binOffsets      [[buffer(5)]],
    device uint*                            binList         [[buffer(6)]],
    constant uint&                          curveCount      [[buffer(7)]],
    device SegAlloc*                        alloc           [[buffer(8)]],
    constant float4x4&                      V               [[buffer(10)]],
    uint                                    gid             [[thread_position_in_grid]]
                                 ) {
    if (gid >= curveCount) return;

    const CubicSeg3D S = curves[gid];

    const float2 view = float2(U.viewWidth, U.viewHeight);
    const float rad = max(S.halfWidthStartPx, S.halfWidthEndPx) + U.antiAliasPx + max(U.bandFieldMaxOffsetPx, 0.0f);

    float4 p0c = MVP * S.p0_world;
    float4 p1c = MVP * S.p1_world;
    float4 p2c = MVP * S.p2_world;
    float4 p3c = MVP * S.p3_world;

    // Early reject: all behind near plane
    if (p0c.w < W_NEAR_CLIP &&
        p1c.w < W_NEAR_CLIP &&
        p2c.w < W_NEAR_CLIP &&
        p3c.w < W_NEAR_CLIP) return;

    // Segment count estimation (pixel tolerance)
    const float tolPx = min(TOLERANCE_MIN, U.antiAliasPx * 0.75f);
    const uint  N     = max(1u, estimateN_cubic(p0c, p1c, p2c, p3c, view, tolPx));
    const float dt    = 1.0f / float(N);

    // Stroke radius in NDC used by your clipper’s plane expansion
    const float2 rad_ndc = float2( (2.0f * rad) / max(view.x, 1.0f),
                                   (2.0f * rad) / max(view.y, 1.0f) );

    // Bin grid invariants
    const uint   BIN_COLS   = (uint)((view.x + BIN_SIZE - 1) / BIN_SIZE);

    // Flat ends of the whole curve, given to every piece (see FlatEnds).
    const FlatEnds flatEnds = makeFlatEnds(S.capFlags, max(S.halfWidthStartPx, S.halfWidthEndPx) + U.antiAliasPx,
                                           view, rad_ndc,
                                           p0c, p1c, p2c, p3c,
                                           p3c, p2c, p1c, p0c);
    if (!flatEnds.valid) return;

    // March in clip space; clip each linear step with Liang–Barsky (expanded)
    float t  = 0.0f;
    float4 prevC = p0c;

    // Camera distance of the control points; the curve's distance is their Bezier blend.
    const float invFar = invFarDistance(S.colorParams);
    const float d0 = normalizedViewDepth(V, S.p0_world, invFar);
    const float d1 = normalizedViewDepth(V, S.p1_world, invFar);
    const float d2 = normalizedViewDepth(V, S.p2_world, invFar);
    const float d3 = normalizedViewDepth(V, S.p3_world, invFar);

    // Colour, width and camera distance at curve parameter t.
    auto attributesAt = [&](float tc) {
        const float u = 1.0f - tc;
        SegEndAttributes a;
        a.color       = mix(S.colorStartCenter, S.colorEndCenter, tc);
        a.halfWidthPx = mix(S.halfWidthStartPx, S.halfWidthEndPx, tc);
        a.distance    = u * u * u * d0 + 3.0f * u * u * tc * d1 + 3.0f * u * tc * tc * d2 + tc * tc * tc * d3;
        return a;
    };
    SegEndAttributes prevA = attributesAt(0.0f);

    for (uint i = 0; i < N; i++) {
        const float tn = min(1.0f, t + dt);
        const float4 currC = evalBezierH(p0c, p1c, p2c, p3c, tn);
        const SegEndAttributes currA = attributesAt(tn);

        // Clip the clip-space segment against expanded clip box
        float4 c0 = prevC;
        float4 c1 = currC;
        SegEndAttributes a0 = prevA;
        SegEndAttributes a1 = currA;

        // Stabilize before Liang-Barsky; a piece entirely behind the near plane is dropped
        if (clipToNearPlane(c0, c1, a0, a1) && liangBarskyClip(c0, c1, a0, a1, rad_ndc)) {
            // Direction rule: if exactly one endpoint is truly inside (no expansion), start from the inside.
            // The colour and width swap with the ends.
             const bool in0 = isInsideClipNoExpand(c0);
             const bool in1 = isInsideClipNoExpand(c1);
             if (!in0 && in1) {
                 float4 tmp = c0; c0 = c1; c1 = tmp;
                 SegEndAttributes tmpA = a0; a0 = a1; a1 = tmpA;
             }

            // Project clipped endpoints to screen space
            const float2 s0 = clipToScreen(c0, view);
            const float2 s1 = clipToScreen(c1, view);

            // Conservative bbox of the *clipped* segment
            float2 mn = floor(min(s0, s1) - rad);
            float2 mx = ceil (max(s0, s1) + rad);

            // Quick reject vs screen rect
            const bool2 outside_min = mx < 0.0f;
            const bool2 outside_max = mn >= view;

            if (!(any(outside_min) || any(outside_max))) {
                const uint outIdx = atomic_fetch_add_explicit(&alloc->next, 1u, memory_order_relaxed);
                if (outIdx < alloc->capacity) {
                    // Emit the *clipped* linear piece in screen space
                    outSegs[outIdx].p0_ss       = s0;
                    outSegs[outIdx].p1_ss       = s1;
                    writeSegEnds(outSegs[outIdx], a0, a1, S.colorParams, S.colorStartCenter, S.colorEndCenter);
                    outSegs[outIdx].aaPx        = U.antiAliasPx;
                    outSegs[outIdx].noiseFloor = S.noiseFloor;
                    outSegs[outIdx].bboxMinSS   = mn;
                    outSegs[outIdx].bboxMaxSS   = mx;

                    outSegs[outIdx].z0_clip = c0.z;
                    outSegs[outIdx].w0_clip = c0.w;
                    outSegs[outIdx].z1_clip = c1.z;
                    outSegs[outIdx].w1_clip = c1.w;

                    outSegs[outIdx].pathID = S.pathID;
                    outSegs[outIdx].segIndex = i;
                    outSegs[outIdx].totalSegs = N;
                    writeFlatEnds(outSegs[outIdx], flatEnds);

                    uint bx0, by0, bx1, by1;
                    binRange(mn, mx, view, bx0, by0, bx1, by1);

                    for (uint by = by0; by <= by1; ++by)
                    for (uint bx = bx0; bx <= bx1; ++bx) {
                        // const float2 binMin = float2(bx, by) * binSizeVec;
                        // const float2 binMax = binMin + binSizeVec;
                        // if (!lineIntersectsBox(s0, s1, binMin, binMax, rad)) continue;

                        const uint bin = by * BIN_COLS + bx;
                        pushSegmentToBin(bin, outIdx, alloc->capacity, binCounts, binOffsets, binList);
                    }

                    if ((i > 0 && i < N) && EMIT_JOIN_DISK) { // FIX: one micro‑disk per interior joint
                        float2 jointSS = s0; // the shared endpoint of this and previous segment after clipping
                        emitJoinDisk(jointSS, S.halfWidthEndPx, view, outSegs, alloc, binCounts, binOffsets, binList);
                    }
                }
            }
        }
        prevC = currC;
        prevA = currA;
        t = tn;
    }
}


















struct PathFragment {
    float depth;
    uint pathID;
    float min_dist_sq;
    float t_param;

    float4 colorStart;
    float4 colorEnd;
    float2 p0;
    float2 p1;
    float hwStart;
    float hwEnd;
    float aa;
    float noiseFloor;

    uint colorMode;          // LINE_COLOR_MODE_*
    float distanceColorT;    // camera-distance blend factor at this pixel (CAMERA_DISTANCE mode)
    uint segIndex;           // the piece in `segs` (its line's flat ends are read from it)
};

// Blend factor from near (0) to far (1) colour for u = view depth / far distance: a logistic
// curve with its midpoint at `offset`, rescaled to be exactly 0 at the camera and exactly 1 at
// the far distance and beyond. Any steepness works; a very large one is a hard step at the
// offset. `uPerPixel` (how much u changes over one pixel) caps the steepness so the central
// part of the transition (12% to 88%) never gets narrower than one pixel: hard edges stay
// anti-aliased. Swift copy: cameraDistanceSigmoid in Line.swift (keep in sync).
[[clang::always_inline]]
inline float logistic(float x) {
    return 1.0f / (1.0f + exp(clamp(-x, -80.0f, 80.0f)));
}

[[clang::always_inline]]
inline float cameraDistanceSigmoid(float u, float steepness, float offset, float uPerPixel) {
    u = saturate(u);
    // The rescaled curve is the same for k and -k. Its central band is 4 / k wide in u.
    const float k = min(min(abs(steepness), 1e6f), 4.0f / max(uPerPixel, 1e-9f));
    if (k < 1e-3f) return u;                        // the limit of a flat logistic is a linear blend
    float o = clamp(offset, -100.0f, 100.0f);
    // f(u; o) = 1 - f(1 - u; 1 - o): evaluate with the midpoint at 0.5 or beyond.
    const bool mirrored = o < 0.5f;
    if (mirrored) { u = 1.0f - u; o = 1.0f - o; }
    float f;
    if (o <= 1.0f) {
        // Midpoint inside the range: s0 <= 0.5 <= s1, so s1 - s0 stays clear of 0.
        const float s  = logistic(k * (u - o));
        const float s0 = logistic(-k * o);
        const float s1 = logistic(k * (1.0f - o));
        f = (s - s0) / (s1 - s0);
    } else {
        // Midpoint beyond the far distance: s, s0 and s1 all lie on the lower tail and can
        // underflow together. Their ratios to s1 only take exp of values <= 0, for any k.
        const float a = k * (u - o), b = k * (1.0f - o), c = -k * o;
        const float rs = exp(a - b) * (1.0f + exp(b)) / (1.0f + exp(a));
        const float r0 = exp(c - b) * (1.0f + exp(b)) / (1.0f + exp(c));
        f = (rs - r0) / (1.0f - r0);
    }
    f = saturate(f);
    return mirrored ? 1.0f - f : f;
}

[[clang::always_inline]]
inline float3 spectralGradient(float t) {
    float3 c0 = float3(0.48f, 0.00f, 1.00f);
    float3 c1 = float3(0.05f, 0.15f, 1.00f);
    float3 c2 = float3(0.00f, 0.85f, 1.00f);
    float3 c3 = float3(0.10f, 1.00f, 0.10f);
    float3 c4 = float3(1.00f, 0.95f, 0.00f);
    float3 c5 = float3(1.00f, 0.42f, 0.00f);
    float3 c6 = float3(1.00f, 0.02f, 0.00f);
    float x = saturate(t) * 6.0f;
    uint i = min(uint(floor(x)), 5u);
    float f = fract(x);
    switch (i) {
        case 0: return mix(c0, c1, f);
        case 1: return mix(c1, c2, f);
        case 2: return mix(c2, c3, f);
        case 3: return mix(c3, c4, f);
        case 4: return mix(c4, c5, f);
        default: return mix(c5, c6, f);
    }
}

[[clang::always_inline]]
inline float lineAlphaAtPoint(float2 sampleP, PathFragment pf, thread float& tLineOut, thread float& rOut) {
    float2 b = pf.p1 - pf.p0;
    float invL2 = 1.0f / max(dot(b, b), 1e-9f);
    float tLine = clamp(dot(sampleP - pf.p0, b) * invL2, 0.0f, 1.0f);
    float2 pClosest = pf.p0 + tLine * b;
    float dist = length(sampleP - pClosest);
    float hwAtT = mix(pf.hwStart, pf.hwEnd, tLine);
    float r = clamp(dist / (hwAtT + pf.aa + 1e-6f), 0.0f, 1.0f);
    tLineOut = tLine;
    rOut = r;
    return smoothstep(hwAtT + pf.aa, hwAtT - pf.aa, dist);
}


// outTex receives this frame; prevTex holds the previous frame (previous-color blend).
// Two textures instead of one read_write texture, so the frame shown is the one just drawn.
kernel void drawLines(
    texture2d<half, access::write>          outTex          [[texture(0)]],
    texture2d<half, access::read>           bandFieldTex    [[texture(1)]],
    texture2d<half, access::read>           prevTex         [[texture(2)]],
    device const LinearSegScreenSpace*      segs            [[buffer(0)]],
    device const atomic_uint*               binCounts       [[buffer(1)]],
    device const uint*                      binOffsets      [[buffer(2)]],
    device const uint*                      binList         [[buffer(3)]],
    constant Uniforms&                      U               [[buffer(4)]],
    device float4*                          randomValues    [[buffer(5)]],
    constant BandFieldUniforms&             bandU           [[buffer(6)]],
    ushort2                                 tid             [[thread_position_in_threadgroup]],
    uint2                                   gid             [[thread_position_in_grid]]
) {
    const uint K_BUFFER_SIZE = 8;
    constexpr float Z_FIGHTING_EPSILON = 1e-5f;

    const int pxIndex = int(gid.x) + int(gid.y);
    float4 randomVec = randomValues[pxIndex % 1000];

    float2 randomVecXY = randomVec.xy;
    float2 randomVecXYMapped = float2(
                                      bellRemapPower(randomVecXY.x, 1),
                                      bellRemapPower(randomVecXY.y, 1)
                                      );

    float2 p = float2(gid) + 0.5f;
    float2 bandDisplacement = float2(0.0f);
    float bandDispersionPx = 0.0f;
    float rainbowBrightness = 1.0f;
    if (bandU.enabled != 0u && bandFieldTex.get_width() > 0 && bandFieldTex.get_height() > 0) {
        uint2 bandCoord = uint2(
            min(gid.x, bandFieldTex.get_width() - 1),
            min(gid.y, bandFieldTex.get_height() - 1)
        );
        float4 bandSample = float4(bandFieldTex.read(bandCoord));
        bandDisplacement = float2(
            (bandSample.r - 0.5f) * bandU.xAmplitudePx,
            (bandSample.g - 0.5f) * bandU.yAmplitudePx
        );
        bandDispersionPx = bandSample.a;
        rainbowBrightness = max(bandSample.b, 0.0f);
        p += bandDisplacement;
    }
    float absBandDispersionPx = abs(bandDispersionPx);
    float2 dispersionDir = (length(bandDisplacement) > 1e-4f)
        ? normalize(bandDisplacement)
        : float2(1.0f, 0.0f);

//    p -= randomVecXYMapped * 25.0;
//    p.x = clamp(p.x, 0.0, float(gid.x) + 0.5f);
//    p.y = clamp(p.y, 0.0, float(gid.y) + 0.5f);

    const float2 view = float2(U.viewWidth, U.viewHeight);

    // Bin lookup
    uint BIN_COLS = (uint)((view.x + BIN_SIZE - 1) / BIN_SIZE);
    uint bin = (gid.y >> BIN_POW) * BIN_COLS + (gid.x >> BIN_POW);

    // Single load of bin count (optimization: removed duplicate load)
    const uint total = min(atomic_load_explicit(&binCounts[bin], memory_order_relaxed), U.lineCapacity);
    uint base = binOffsets[bin];

    // Threadgroup staging buffers - keeping separate arrays for better access patterns
    threadgroup uint tgPathID[KMAX_PER_BIN];
    threadgroup float2 tgP0[KMAX_PER_BIN];
    threadgroup float2 tgP1[KMAX_PER_BIN];
    threadgroup float tgInvW0[KMAX_PER_BIN];
    threadgroup float tgInvW1[KMAX_PER_BIN];
    threadgroup float tgZ_over_W0[KMAX_PER_BIN];
    threadgroup float tgZ_over_W1[KMAX_PER_BIN];
    threadgroup float tgHWStart[KMAX_PER_BIN];
    threadgroup float tgHWEnd[KMAX_PER_BIN];
    threadgroup float tgAA[KMAX_PER_BIN];
    threadgroup float2 tgMN[KMAX_PER_BIN];
    threadgroup float2 tgMX[KMAX_PER_BIN];
    threadgroup float2 tgB[KMAX_PER_BIN];
    threadgroup float tgInvL2[KMAX_PER_BIN];
    threadgroup float tgP0dotB[KMAX_PER_BIN];
    threadgroup float tgR2[KMAX_PER_BIN];
    threadgroup float4 tgColorStartCenter[KMAX_PER_BIN];
    threadgroup float4 tgColorEndCenter[KMAX_PER_BIN];

    threadgroup float tgNoiseFloor[KMAX_PER_BIN];

    threadgroup uint   tgColorMode[KMAX_PER_BIN];
    threadgroup float2 tgDistanceOverW[KMAX_PER_BIN];    // (distance0 / w0, distance1 / w1)
    threadgroup float2 tgDistanceSigmoid[KMAX_PER_BIN];  // (steepness, offset)

    threadgroup uint   tgSegIndex[KMAX_PER_BIN];
    threadgroup float4 tgFlatStart[KMAX_PER_BIN];
    threadgroup float4 tgFlatEnd[KMAX_PER_BIN];
    threadgroup float2 tgFlatEndRadius[KMAX_PER_BIN];

    PathFragment pathFragments[K_BUFFER_SIZE];
    for (uint i = 0; i < K_BUFFER_SIZE; ++i) {
        pathFragments[i].depth = FLT_MAX;
    }

    half4 prev = prevTex.read(gid);
    float3 final_rgb = U.backgroundColor;
    final_rgb = final_rgb + float3(prev.rgb) * U.previousColorVisibility;


    // Path aware fragment collection
    uint processed = 0;
    while (processed < total) {
        const uint batch = min(KMAX_PER_BIN, total - processed);
        const uint start = base + processed;

        // Cooperative loading with SIMD optimization
        const uint lanes = BIN_SIZE * BIN_SIZE;
        const uint lane = tid.y * BIN_SIZE + tid.x;
        for (uint i = lane; i < batch; i += lanes) {
            const uint idx = binList[start + i];
            device const LinearSegScreenSpace* S = segs + idx;

            float inv_w0 = 1.0f / S->w0_clip;
            float inv_w1 = 1.0f / S->w1_clip;

            float hwStart = S->halfWidthStartPx;
            float hwEnd = S->halfWidthEndPx;
            float hwMax = max(hwStart,hwEnd);
            float aa = S->aaPx;

            float pad = hwMax + aa + absBandDispersionPx;
            float2 mn = S->bboxMinSS;
            float2 mx = S->bboxMaxSS;
            mn -= float2(pad, pad);
            mx += float2(pad, pad);

            float2 b = S->p1_ss - S-> p0_ss;
            float l2 = max(dot(b, b), 1e-9f);

            tgPathID[i] = S->pathID;
            tgP0[i] = S->p0_ss;
            tgP1[i] = S->p1_ss;
            tgMN[i] = mn;
            tgMX[i] = mx;
            tgInvW0[i] = inv_w0;
            tgInvW1[i] = inv_w1;
            tgZ_over_W0[i] = S->z0_clip * inv_w0;
            tgZ_over_W1[i] = S->z1_clip * inv_w1;
            tgHWStart[i] = hwStart;
            tgHWEnd[i] = hwEnd;
            tgAA[i] = aa;
            tgB[i] = b;
            tgInvL2[i] = 1.0f / l2;
            tgP0dotB[i] = dot(S->p0_ss, b);
            tgR2[i] = (hwMax + S->aaPx + absBandDispersionPx) * (hwMax + S->aaPx + absBandDispersionPx);
            tgColorStartCenter[i] = S->colorStartCenter;
            tgColorEndCenter[i] = S->colorEndCenter;
            tgNoiseFloor[i] = S->noiseFloor;
            tgColorMode[i] = S->colorParams.mode;
            tgDistanceOverW[i] = float2(S->distance0 * inv_w0, S->distance1 * inv_w1);
            tgDistanceSigmoid[i] = float2(S->colorParams.steepness, S->colorParams.offset);
            tgSegIndex[i] = idx;
            tgFlatStart[i] = S->flatStart;
            tgFlatEnd[i] = S->flatEnd;
            tgFlatEndRadius[i] = S->flatEndRadius;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);




        // Extract into pathFragments

        for (uint i = 0; i < batch; ++i) {
            // Discard if point is out of bounds
            if (any (p < tgMN[i]) || any(p > tgMX[i])) continue;

            // Bounding box debug
            final_rgb += float3(0.0, 0.4, 1.0) * U.boundingBoxVisibility;


            float2 b = tgB[i];
            float invL2 = tgInvL2[i];


            float tLine = clamp((dot(p, b) - tgP0dotB[i]) * invL2, 0.0f, 1.0f);
            // float tLine = clamp((dot(p_sample, b) - tgP0dotB[i]) * invL2, 0.0f, 1.0f);


            float2 p_closest = tgP0[i] + tLine * b;

            float2 dvec = p - p_closest;


            float d2 = dot(dvec, dvec);
            if(d2 > tgR2[i]) continue;

            // Past a flat end of its line (also for the colour-dispersion samples around p).
            const float2 flatR = tgFlatEndRadius[i];
            if (any(flatR > 0.0f)
                && (isPastFlatEnd(p, tgFlatStart[i], flatR.x, tgAA[i], absBandDispersionPx)
                    || isPastFlatEnd(p, tgFlatEnd[i], flatR.y, tgAA[i], absBandDispersionPx))) continue;

            float inv_w = mix(tgInvW0[i], tgInvW1[i], tLine);
            float z_over_w = mix(tgZ_over_W0[i], tgZ_over_W1[i], tLine);

            float current_depth = z_over_w / inv_w;
            uint current_pathID = tgPathID[i];

            bool joined = false;
            for (uint j = 0; j < K_BUFFER_SIZE; ++j) {
                if(pathFragments[j].pathID == current_pathID
                   && abs(pathFragments[j].depth - current_depth) < Z_FIGHTING_EPSILON) {
                    pathFragments[j].min_dist_sq = min(pathFragments[j].min_dist_sq, d2);
                    joined = true;
                    break;
                }
            }

            if(!joined) {
                if (current_depth < pathFragments[K_BUFFER_SIZE - 1].depth) {
                    // Camera-distance colour: perspective-correct view depth at this pixel
                    // through the sigmoid.
                    const uint colorMode = tgColorMode[i];
                    float distanceColorT = 0.0f;
                    if (colorMode == LINE_COLOR_MODE_CAMERA_DISTANCE) {
                        const float2 distanceOverW = tgDistanceOverW[i];
                        const float distanceOverWAtT = mix(distanceOverW.x, distanceOverW.y, tLine);
                        const float distance = distanceOverWAtT / inv_w;
                        // Change of the distance over one pixel along the line: the derivative of
                        // (distance / w) / (1 / w) along the segment, over its length in pixels.
                        const float dDistanceDt = ((distanceOverW.y - distanceOverW.x) * inv_w
                                                   - distanceOverWAtT * (tgInvW1[i] - tgInvW0[i])) / (inv_w * inv_w);
                        const float distancePerPixel = abs(dDistanceDt) * sqrt(tgInvL2[i]);
                        distanceColorT = cameraDistanceSigmoid(distance, tgDistanceSigmoid[i].x,
                                                               tgDistanceSigmoid[i].y, distancePerPixel);
                    }

                    bool inserted = false;
                    // Shift fragments to make space
                    for (uint j = K_BUFFER_SIZE - 1; j > 0; --j) {
                        if (current_depth < pathFragments[j - 1].depth) {
                            pathFragments[j] = pathFragments[j - 1];
                        } else {
                            pathFragments[j] = {
                                current_depth,
                                current_pathID,
                                d2,
                                tLine,
                                tgColorStartCenter[i],
                                tgColorEndCenter[i],
                                tgP0[i],
                                tgP1[i],
                                tgHWStart[i],
                                tgHWEnd[i],
                                tgAA[i],
                                tgNoiseFloor[i],
                                colorMode,
                                distanceColorT,
                                tgSegIndex[i]
                            };
                            inserted = true;
                            break;
                        }
                    }
                    if (!inserted) {
                        pathFragments[0] = {
                            current_depth,
                            current_pathID,
                            d2,
                            tLine,
                            tgColorStartCenter[i],
                            tgColorEndCenter[i],
                            tgP0[i],
                            tgP1[i],
                            tgHWStart[i],
                            tgHWEnd[i],
                            tgAA[i],
                            tgNoiseFloor[i],
                            colorMode,
                            distanceColorT,
                            tgSegIndex[i]
                        };
                    }
                }
            }
        }

        threadgroup_barrier(mem_flags::mem_threadgroup);
        processed += batch;
    }

    // TODO: KEEP GLITCH ART FUNCTIONALITIES BY RANDOMLY CONFIGURING COLOR FROM E.G. FIRST SEGMENT IN THE THREAD GROUP



    if (((bin & 1u) == 0u)) final_rgb += U.debugBins * float3(0.1);
    final_rgb += float3(float(total) / 10.0) * U.binVisibility;

    // PASS 2A: Group fragments by pathID and blend within each path
    float4 pathColors[K_BUFFER_SIZE];
    uint uniquePathCount = 0;
    uint processedPaths[K_BUFFER_SIZE];

    // Initialize path tracking
    for (uint i = 0; i < K_BUFFER_SIZE; ++i) {
        pathColors[i] = float4(0.0, 0.0, 0.0, 0.0);
        processedPaths[i] = UINT_MAX;
    }

    // Process each fragment and group by pathID
    for (int i = K_BUFFER_SIZE - 1; i >= 0; --i) {
        if (pathFragments[i].depth >= FLT_MAX) continue;

        PathFragment pf = pathFragments[i];

        // The flat ends of this fragment's line cut every sample square to the line.
        device const LinearSegScreenSpace& piece = segs[pf.segIndex];
        const float4 flatStart = piece.flatStart;
        const float4 flatEnd = piece.flatEnd;
        const float2 flatR = piece.flatEndRadius;
        auto flatCoverage = [&](float2 q) {
            return flatEndCoverage(q, flatStart, flatR.x, pf.aa) * flatEndCoverage(q, flatEnd, flatR.y, pf.aa);
        };

        float baseTLine = 0.0f;
        float r = 0.0f;
        float baseAlpha = lineAlphaAtPoint(p, pf, baseTLine, r) * flatCoverage(p);
        // Camera-distance mode blends near/far colour by depth instead of position on the line.
        const bool distanceColored = pf.colorMode == LINE_COLOR_MODE_CAMERA_DISTANCE;
        float4 fragmentColor = mix(pf.colorStart, pf.colorEnd, distanceColored ? pf.distanceColorT : baseTLine);
        fragmentColor.a *= baseAlpha;

        // Apply debug gradient if enabled.
        float4 debug_gradient = mix(float4(U.lineDebugGradientStartColor, 1.0),
                                   float4(U.lineDebugGradientEndColor, 1.0),
                                   baseTLine) * U.lineDebugGradientStrength;
        fragmentColor.rgb = fragmentColor.rgb * U.lineColorStrength + debug_gradient.rgb;

        if (absBandDispersionPx > 0.01f) {
            float3 spectralPremul = float3(0.0f);
            float spectralAlpha = 0.0f;
            constexpr uint SPECTRAL_TAPS = 31u;
            constexpr float spectralWeight = 1.0f / 15.5f;

            for (uint tap = 0; tap < SPECTRAL_TAPS; ++tap) {
                float spectralT = (float(tap) + 0.5f) / float(SPECTRAL_TAPS);
                float spectralOffset = spectralT * 2.0f - 1.0f;
                float2 tapP = p + dispersionDir * (spectralOffset * bandDispersionPx);
                float tapTLine = 0.0f;
                float tapR = 0.0f;
                float tapAlpha = lineAlphaAtPoint(tapP, pf, tapTLine, tapR) * flatCoverage(tapP);
                if (tapAlpha <= 0.0f) continue;

                float4 tapSource = mix(pf.colorStart, pf.colorEnd, distanceColored ? pf.distanceColorT : tapTLine);
                float4 tapDebug = mix(float4(U.lineDebugGradientStartColor, 1.0),
                                      float4(U.lineDebugGradientEndColor, 1.0),
                                      tapTLine) * U.lineDebugGradientStrength;
                float3 sourceRGB = tapSource.rgb * U.lineColorStrength + tapDebug.rgb;
                float tapA = tapSource.a * tapAlpha * spectralWeight;

                // White source colour behaves like full-spectrum light; saturated
                // source colours filter the spectrum into tinted rainbows.
                spectralPremul += spectralGradient(spectralT) * sourceRGB * tapA * rainbowBrightness;
                spectralAlpha += tapA;
            }

            spectralAlpha = saturate(spectralAlpha);
            if (spectralAlpha > 1e-6f) {
                float4 spectralColor = float4(spectralPremul / spectralAlpha, spectralAlpha);
                fragmentColor = spectralColor + fragmentColor * (1.0f - spectralColor.a);
            }
        }

        // Find or create path entry
        int pathIndex = -1;
        for (uint j = 0; j < uniquePathCount; ++j) {
            if (processedPaths[j] == pf.pathID) {
                pathIndex = int(j);
                break;
            }
        }

        if (pathIndex == -1 && uniquePathCount < K_BUFFER_SIZE) {
            pathIndex = int(uniquePathCount);
            processedPaths[uniquePathCount] = pf.pathID;
            uniquePathCount++;
        }

        if (pathIndex >= 0) {
            // Blend this fragment with existing path color using "over" blending
//            float4 existing = pathColors[pathIndex];
//            pathColors[pathIndex] = float4(
//                mix(existing.rgb, fragmentColor.rgb, fragmentColor.a),
//                existing.a + fragmentColor.a * (1.0 - existing.a)
//            );
            // FIX: switch to premultiplied-alpha compositing within a path
            float4 existing = pathColors[pathIndex];

            // Convert fragment to premultiplied RGB
            uint hashedIndex = hash3(gid.x, gid.y, pxIndex);
            uint moduloHashedIndex = hashedIndex % 1000u;
            float randomBoolValue = clamp(round(pf.noiseFloor + randomValues[moduloHashedIndex % 1000].x
                                          * (0.5 +
                                             (1.0 - pow(smoothstep(0.0, 1.0, r), 1.0))
                                             * 0.5)), 0.0, 1.0);

            float  a_frag   = fragmentColor.a * randomBoolValue;
            float3 rgb_prem = fragmentColor.rgb * a_frag;

            // Premultiplied "over":
            // C = Cs + Cd*(1 - As)
            // A = As + Ad*(1 - As)
            float3 out_rgb = existing.rgb + rgb_prem * (1.0 - existing.a);
            float  out_a   = existing.a   + a_frag   * (1.0 - existing.a);

            pathColors[pathIndex] = float4(out_rgb, out_a);
            // END FIX
        }
    }

    // PASS 2B: Additively blend the path colors
    for (uint i = 0; i < uniquePathCount; ++i) {
        float4 pathColor = pathColors[i];
        if (pathColor.a > 0.0) {
            // Additive blending between paths
            // final_rgb = min(final_rgb + pathColor.rgb * pathColor.a, float3(1.0));
            // final_rgb = mix(final_rgb, pathColor.rgb, pathColor.a);

            // FIX: paths are stored premultiplied; unpremultiply before straight-alpha mix
            float3 src_straight = (pathColor.a > 1e-6f) ? (pathColor.rgb / pathColor.a) : pathColor.rgb;
            final_rgb = mix(final_rgb, src_straight, pathColor.a);
            // END FIX

        }
    }

    // Use half precision for output (optimization)
    outTex.write(half4(half3(final_rgb), 1.0h), gid);
};







struct VertexUniforms {
    float4x4 projectionMatrix;  // 64 bytes
    float4x4 viewMatrix;        // 64 bytes
    float rotationAngle;        // 4 bytes
    float3 _padding;            // 12 bytes to align to 16 bytes
};

struct VertexOut {
    float4 position [[ position ]];
    float2 uv;
    float pointsize [[point_size]];
};

// Backdrop shader is used to make visual the output of the compute shader part of the pipeline
// Backdrop vertex shader
vertex VertexOut compute_vertex(uint vertexID [[vertex_id]]) {
    VertexOut out;

    // Define vertices of a full-screen quad in NDC
    float2 vertices[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    float2 uvs[4] = {
        float2(0.0, 0.0),
        float2(1.0, 0.0),
        float2(0.0, 1.0),
        float2(1.0, 1.0)
    };

    out.position = float4(vertices[vertexID], 0.0, 1.0);
    out.uv = uvs[vertexID];
    // UV coordinates corresponding to vertex positions
    // out.uv = vertices[vertexID] * 0.5 + 0.5;

    return out;
}

// ============================================================================
// Spectral Chromatic Aberration
// Physically-based dispersion using CIE color matching functions
// ============================================================================

// CIE 1931 2-degree color matching functions (simplified, 9 samples from 400-700nm)
// These convert spectral radiance to XYZ tristimulus values
constant float WAVELENGTHS[9] = { 400, 440, 480, 520, 550, 580, 620, 660, 700 };

// CIE x̄(λ) color matching function
constant float CIE_X[9] = { 0.0143, 0.3483, 0.0956, 0.0633, 0.4334, 0.9163, 0.8544, 0.1649, 0.0114 };
// CIE ȳ(λ) color matching function
constant float CIE_Y[9] = { 0.0004, 0.0230, 0.1693, 0.7100, 0.9950, 0.8700, 0.3810, 0.0610, 0.0041 };
// CIE z̄(λ) color matching function
constant float CIE_Z[9] = { 0.0679, 1.7826, 0.8130, 0.0782, 0.0087, 0.0017, 0.0002, 0.0000, 0.0000 };

// Convert XYZ to linear sRGB (D65 illuminant)
float3 XYZtoRGB(float3 xyz) {
    float3x3 M = float3x3(
        float3( 3.2404542, -0.9692660,  0.0556434),
        float3(-1.5371385,  1.8760108, -0.2040259),
        float3(-0.4985314,  0.0415560,  1.0572252)
    );
    return M * xyz;
}

// Cauchy dispersion model: offset scales with 1/λ² relative to reference wavelength
// This models how refractive index varies with wavelength in real glass
float cauchyDispersion(float wavelength, float referenceWavelength) {
    float refSq = referenceWavelength * referenceWavelength;
    float lamSq = wavelength * wavelength;
    // Offset is zero at reference wavelength, negative for longer λ, positive for shorter λ
    return (refSq / lamSq) - 1.0;
}

// Backdrop fragment shader with chromatic aberration
fragment float4 compute_fragment(
    VertexOut in [[stage_in]],
    texture2d<float> lineTexture [[texture(0)]],
    constant ChromaticAberrationParams& ca [[buffer(0)]]
) {
    float2 texSize = float2(lineTexture.get_width(), lineTexture.get_height());
    float2 uv = in.position.xy / texSize;

    // Early exit if CA disabled
    if (ca.intensity < 0.001) {
        constexpr sampler s(coord::pixel);
        return lineTexture.sample(s, in.position.xy);
    }

    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);

    // Calculate direction and falloff for radial/uniform modes
    float2 dir;
    float falloff;

    if (ca.useRadialMode) {
        float2 center = float2(0.5, 0.5);
        float2 fromCenter = uv - center;
        float dist = length(fromCenter);
        dir = normalize(fromCenter + 1e-6);
        falloff = pow(dist * 2.0, ca.radialPower);
    } else {
        dir = ca.direction;
        falloff = 1.0;
    }

    float4 aberrated;

    if (ca.useSpectralMode) {
        // ====================================================================
        // SPECTRAL MODE: Physically-based continuous spectrum dispersion
        // ====================================================================

        // Accumulate XYZ tristimulus values by sampling at multiple wavelengths
        float3 xyz = float3(0.0);
        float totalWeight = 0.0;

        for (int i = 0; i < 9; i++) {
            float wavelength = WAVELENGTHS[i];

            // Calculate dispersion offset for this wavelength using Cauchy model
            float dispersion = cauchyDispersion(wavelength, ca.referenceWavelength);
            float2 offset = dir * ca.dispersionStrength * dispersion * falloff / texSize;

            // Sample the image at the dispersed position
            float4 sample_color = lineTexture.sample(s, uv + offset);

            // Convert sampled RGB to approximate spectral radiance at this wavelength
            // This is an approximation - we weight by how much this wavelength contributes to RGB
            float3 cmf = float3(CIE_X[i], CIE_Y[i], CIE_Z[i]);
            float weight = cmf.x + cmf.y + cmf.z;

            // Estimate spectral radiance from RGB sample
            // Weight R, G, B channels by their spectral sensitivity at this wavelength
            float spectralRadiance;
            if (wavelength < 490) {
                // Blue-violet region: primarily B channel
                spectralRadiance = sample_color.b * 0.7 + sample_color.g * 0.2 + sample_color.r * 0.1;
            } else if (wavelength < 580) {
                // Green-yellow region: primarily G channel
                spectralRadiance = sample_color.g * 0.7 + sample_color.r * 0.2 + sample_color.b * 0.1;
            } else {
                // Orange-red region: primarily R channel
                spectralRadiance = sample_color.r * 0.7 + sample_color.g * 0.2 + sample_color.b * 0.1;
            }

            // Accumulate XYZ using color matching functions
            xyz += cmf * spectralRadiance;
            totalWeight += weight;
        }

        // Normalize
        xyz /= totalWeight / 3.0;

        // Convert XYZ to RGB
        float3 rgb = XYZtoRGB(xyz);

        // Clamp to valid range
        rgb = clamp(rgb, 0.0, 1.0);

        // Preserve original alpha
        float a = lineTexture.sample(s, uv).a;
        aberrated = float4(rgb, a);

    } else {
        // ====================================================================
        // RGB MODE: Simple per-channel offset (stylized, not physically accurate)
        // ====================================================================

        float2 offsetR = dir * ca.redOffset * falloff / texSize;
        float2 offsetG = dir * ca.greenOffset * falloff / texSize;
        float2 offsetB = dir * ca.blueOffset * falloff / texSize;

        float r = lineTexture.sample(s, uv + offsetR).r;
        float g = lineTexture.sample(s, uv + offsetG).g;
        float b = lineTexture.sample(s, uv + offsetB).b;
        float a = lineTexture.sample(s, uv).a;

        aberrated = float4(r, g, b, a);
    }

    float4 original = lineTexture.sample(s, uv);
    return mix(original, aberrated, ca.intensity);
}

// Composites the pre-rasterized live-code overlay (premultiplied BGRA) over the frame.
// compute_vertex maps NDC bottom-left to uv (0,0); CGBitmapContext rows are stored top-down,
// so v is flipped.
fragment float4 code_overlay_fragment(
    VertexOut in [[stage_in]],
    texture2d<float> overlay [[texture(0)]]
) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    return overlay.sample(s, float2(in.uv.x, 1.0 - in.uv.y));
}

// Copies the live post-process output (rgba16Float, same size as the drawable) to the
// drawable, pixel for pixel. Values outside 0...1 are clamped by the bgra8Unorm target.
fragment float4 post_process_copy_fragment(
    VertexOut in [[stage_in]],
    texture2d<float, access::read> source [[texture(0)]]
) {
    uint2 p = min(uint2(in.position.xy), uint2(source.get_width() - 1, source.get_height() - 1));
    return source.read(p);
}

// Vertex shader
vertex VertexOut vertex_main(const device float3* vertices [[ buffer(0) ]],
                          constant VertexUniforms& uniforms [[ buffer(1) ]],
                          uint vertexID [[ vertex_id ]]) {
    VertexOut out;
    // Mapping to clip space
    out.position = float4(
                          vertices[vertexID].x * 1.0,
                          vertices[vertexID].y * 1.0,
                          vertices[vertexID].z * 0.01 + 0.5,
                          1.0);
    out.pointsize = 5.0;

    return out;
}

// Fragment shader
fragment float4 fragment_main(const device float4* color [[ buffer(0) ]]) {

    Shader_Triangle test;
    return float4(1, 1, 1, 0.8);
    return *color;
}
