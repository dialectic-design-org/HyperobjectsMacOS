//
//  RenderResolution.swift
//  HyperobjectsMacOS
//
//  Fixed render resolution: the drawable (and the Syphon output) has an exact pixel size,
//  independent of the window. The CAMetalLayer scales it into the view, keeping the aspect
//  ratio (bars fill the rest), or the window is locked to the size that shows it 1:1.
//

import CoreGraphics
import QuartzCore

/// How the layer scales a fixed-resolution drawable into the view.
enum RenderScalingFilter: String, CaseIterable, Identifiable {
    case smooth = "Smooth (linear)"
    case pixelated = "Pixelated (nearest)"

    var id: String { rawValue }

    var layerFilter: CALayerContentsFilter {
        switch self {
        case .smooth: return .linear
        case .pixelated: return .nearest
        }
    }
}

struct RenderResolutionPreset: Identifiable {
    let label: String
    let width: Int
    let height: Int

    var id: String { label }
}

/// What a render view passes to its MTKView: the drawable size to use (nil = follow the view)
/// and how to scale it.
struct DrawableSizing: Equatable {
    var fixedPixelSize: CGSize?
    var filter: RenderScalingFilter
}

/// Where a render view sits: reported by the MTKView so the window can be locked to a size.
struct RenderViewportMetrics: Equatable {
    /// Pixels per point of the window's display.
    var backingScale: CGFloat
    /// Largest window content size (points) that fits on the window's screen, or nil if unknown.
    var maxContentSize: CGSize?
}

enum RenderResolution {
    static let minPixels = 16
    /// Matches the bin buffers the renderer allocates up front (`MetalRenderer.maxViewSize`).
    static let maxPixels = 8192

    static let presets: [RenderResolutionPreset] = [
        RenderResolutionPreset(label: "1024²", width: 1024, height: 1024),
        RenderResolutionPreset(label: "2048²", width: 2048, height: 2048),
        RenderResolutionPreset(label: "4096²", width: 4096, height: 4096),
        RenderResolutionPreset(label: "1920×1080", width: 1920, height: 1080),
        RenderResolutionPreset(label: "3840×2160", width: 3840, height: 2160),
        RenderResolutionPreset(label: "1080×1920", width: 1080, height: 1920),
    ]

    static func clampPixels(_ value: Int) -> Int {
        min(max(value, minPixels), maxPixels)
    }

    /// The largest rect with `content`'s aspect ratio that fits centred in `bounds`.
    static func aspectFitRect(content: CGSize, in bounds: CGSize) -> CGRect {
        guard content.width > 0, content.height > 0, bounds.width > 0, bounds.height > 0 else {
            return CGRect(origin: .zero, size: bounds)
        }
        let scale = min(bounds.width / content.width, bounds.height / content.height)
        let size = CGSize(width: content.width * scale, height: content.height * scale)
        return CGRect(x: (bounds.width - size.width) / 2,
                      y: (bounds.height - size.height) / 2,
                      width: size.width,
                      height: size.height)
    }

    /// Content size (points) for a window locked to `pixelSize`: one drawable pixel per display
    /// pixel, shrunk (aspect preserved) when that does not fit in `maxContentSize`.
    /// `scale` is the displayed size relative to 1:1, at most 1.
    static func lockedContentSize(pixelSize: CGSize,
                                  backingScale: CGFloat,
                                  maxContentSize: CGSize?) -> (size: CGSize, scale: CGFloat) {
        let pointScale = backingScale > 0 ? backingScale : 1
        let oneToOne = CGSize(width: pixelSize.width / pointScale, height: pixelSize.height / pointScale)
        guard let maxContentSize, maxContentSize.width > 0, maxContentSize.height > 0,
              oneToOne.width > 0, oneToOne.height > 0 else {
            return (oneToOne, 1)
        }
        let scale = min(1, maxContentSize.width / oneToOne.width, maxContentSize.height / oneToOne.height)
        let size = CGSize(width: (oneToOne.width * scale).rounded(.down),
                          height: (oneToOne.height * scale).rounded(.down))
        return (size, scale)
    }
}
