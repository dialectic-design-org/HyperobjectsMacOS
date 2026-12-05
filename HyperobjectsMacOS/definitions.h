//
//  definitions.h
//  HyperobjectsMacOS
//
//  Created by Erwin Hoogerwoord on 05/02/2025.
//

#ifndef definitions_h
#define definitions_h

#include <simd/simd.h>

#define MAX_DASH_SEGMENTS 8
#define ARC_LUT_SAMPLES   32
#define DOT_PX2 36.0f


#define BIN_POW 7
#define BIN_SIZE (1 << BIN_POW)
#define lineCount 10000

#define KMAX_PER_BIN 16u  // clamp for safety

struct Shader_Triangle {
    vector_float3 normals[3];
    vector_float3 colors[3];
};


struct Uniforms {
    int viewWidth;
    int viewHeight;
    vector_float3 backgroundColor;
    float antiAliasPx;
    
    float debugBins;
    float binVisibility;
    float boundingBoxVisibility;
    
    float lineColorStrength;
    float lineDebugGradientStrength;
    
    vector_float3 lineDebugGradientStartColor;
    vector_float3 lineDebugGradientEndColor;
    
    float blendRadius;
    float blendIntensity;
    float previousColorVisibility;

    float bandFieldMaxOffsetPx;
    uint32_t lineCapacity;
};

struct BandFieldBand {
    float center;
    float halfWidth;
    float featherW;
    float centerL;
    float halfLength;
    float featherL;
    float alpha;
    vector_float4 colorStart;
    vector_float4 colorEnd;
    uint32_t axis;
    uint32_t gradMode;
    float dispersionPx;
    float rainbowBrightness;
    uint32_t featherWMode;
    uint32_t featherLMode;
};

struct BandFieldUniforms {
    uint32_t bandCount;
    uint32_t enabled;
    float xAmplitudePx;
    float yAmplitudePx;
    uint32_t previewMode;
    uint32_t _padding0;
    uint32_t _padding1;
    uint32_t _padding2;
};

struct ChromaticAberrationParams {
    float intensity;          // 0.0-1.0, blend with original
    float redOffset;          // Pixels, typically negative (-3.0) [RGB mode only]
    float greenOffset;        // Pixels, typically 0.0 [RGB mode only]
    float blueOffset;         // Pixels, typically positive (3.0) [RGB mode only]
    float radialPower;        // Falloff exponent (1.0=linear, 2.0=quadratic)
    int useRadialMode;        // 1=radial from center, 0=uniform direction
    vector_float2 direction;  // Direction for uniform mode (normalized)
    int useSpectralMode;      // 1=physically-based spectral, 0=RGB split
    float dispersionStrength; // Pixels at 400nm wavelength [spectral mode]
    float referenceWavelength;// Reference wavelength (no shift), typically 550nm
};


#define POST_PROCESS_PARAM_COUNT 16
#define POST_PROCESS_MIDI_COUNT 8

/// Uniforms of the live-coded post-process shader. The shader is compiled at runtime from
/// source, so it cannot include this header: PostProcessShaderSource.prelude declares the
/// same struct in MSL. Keep both in sync (PostProcessShaderTests checks the size).
struct PostProcessUniforms {
    vector_int2 size;
    float time;
    uint32_t frame;
    float audio;
    float audioSmoothed;
    float params[POST_PROCESS_PARAM_COUNT];
    float knobs[POST_PROCESS_MIDI_COUNT];
    float pads[POST_PROCESS_MIDI_COUNT];
};


/// How a line is coloured; mirrors LineColorMode in Line.swift.
/// ENDPOINT_GRADIENT: colorStartCenter → colorEndCenter along the line.
/// CAMERA_DISTANCE:   colorStartCenter is the colour at the camera, colorEndCenter the colour at
///                    farDistance and beyond; each pixel blends them by a sigmoid of its planar
///                    view depth (distance from the camera along the view axis).
#define LINE_COLOR_MODE_ENDPOINT_GRADIENT 0u
#define LINE_COLOR_MODE_CAMERA_DISTANCE   1u

/// Colouring of one line, carried unchanged from the 3D segment to its screen-space pieces.
/// farDistance, steepness and offset are only used in CAMERA_DISTANCE mode; offset is the
/// sigmoid midpoint as a fraction of farDistance.
struct LineColorParams {
    uint32_t mode;
    float farDistance;
    float steepness;
    float offset;
};

/// Which ends of a line are flat (LineCap.flat in Line.swift; bits of capFlags). An end without
/// its bit is round. A flat end is cut square to the line exactly at its end point on screen.
#define LINE_CAP_FLAT_START 1u
#define LINE_CAP_FLAT_END   2u

struct LinearSeg3D {
    int pathID;
    vector_float4 p0_world;
    vector_float4 p1_world;
    float halfWidthStartPx;
    float halfWidthEndPx;
    float aaPx;
    float noiseFloor;
    
    vector_float4 colorStartLeft;
    vector_float4 colorStartCenter;
    vector_float4 colorStartRight;
    
    vector_float2 transStartLeft;
    vector_float2 transStartRight;
    
    
    vector_float4 colorEndLeft;
    vector_float4 colorEndCenter;
    vector_float4 colorEndRight;
    
    vector_float2 transEndLeft;
    vector_float2 transEndRight;

    struct LineColorParams colorParams;
    uint32_t capFlags;          // LINE_CAP_FLAT_*
};

struct QuadraticSeg3D {
    int pathID;
    vector_float4 p0_world;
    vector_float4 p1_world;
    vector_float4 p2_world;
    float halfWidthStartPx;
    float halfWidthEndPx;
    float aaPx;
    float noiseFloor;

    vector_float4 colorStartCenter;
    vector_float4 colorEndCenter;

    struct LineColorParams colorParams;
    uint32_t capFlags;          // LINE_CAP_FLAT_*
};

struct CubicSeg3D {
    int pathID;
    vector_float4 p0_world;
    vector_float4 p1_world;
    vector_float4 p2_world;
    vector_float4 p3_world;
    float halfWidthStartPx;
    float halfWidthEndPx;
    float aaPx;
    float noiseFloor;

    vector_float4 colorStartCenter;
    vector_float4 colorEndCenter;

    struct LineColorParams colorParams;
    uint32_t capFlags;          // LINE_CAP_FLAT_*
};

struct LinearSegScreenSpace {
    vector_float2 p0_ss;
    vector_float2 p1_ss;
    float halfWidthStartPx;
    float halfWidthEndPx;
    float aaPx;
    float noiseFloor;
    
    vector_float2 bboxMinSS;
    vector_float2 bboxMaxSS;
    
    vector_float4 colorStartCenter;
    vector_float4 colorEndCenter;
    
    float z0_clip;
    float w0_clip;
    float z1_clip;
    float w1_clip;

    int pathID;
    short segIndex;
    short totalSegs;

    struct LineColorParams colorParams;
    /// Planar view depth of each end divided by colorParams.farDistance (CAMERA_DISTANCE mode).
    float distance0;
    float distance1;

    /// The flat ends of the line this piece belongs to, the same for every piece of the line
    /// (a piece's own ends can be clipped or turned around). xy: the end point on screen (px,
    /// not clamped to the view); zw: unit direction pointing away from the line. Every piece is
    /// cut beyond a flat end, within flatEndRadius of its end point (flatEndCoverage in
    /// Shaders.metal).
    vector_float4 flatStart;
    vector_float4 flatEnd;
    /// (start, end). 0: nothing to cut (a round end, or an end off screen or behind the camera).
    vector_float2 flatEndRadius;
};


#endif /* definitions_h */
