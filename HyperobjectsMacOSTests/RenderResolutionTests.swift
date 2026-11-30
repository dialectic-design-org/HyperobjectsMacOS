//
//  RenderResolutionTests.swift
//  HyperobjectsMacOSTests
//

import Testing
import Foundation
@testable import HyperobjectsMacOS

struct RenderResolutionTests {

    @Test func pixelSizeIsClampedToRendererLimits() {
        #expect(RenderResolution.clampPixels(0) == RenderResolution.minPixels)
        #expect(RenderResolution.clampPixels(2048) == 2048)
        #expect(RenderResolution.clampPixels(100_000) == RenderResolution.maxPixels)
    }

    @Test func squareRenderInWideViewGetsSideBars() {
        let rect = RenderResolution.aspectFitRect(content: CGSize(width: 2000, height: 2000),
                                                  in: CGSize(width: 1600, height: 800))
        #expect(rect == CGRect(x: 400, y: 0, width: 800, height: 800))
    }

    @Test func wideRenderInSquareViewGetsTopAndBottomBars() {
        let rect = RenderResolution.aspectFitRect(content: CGSize(width: 1920, height: 1080),
                                                  in: CGSize(width: 960, height: 960))
        #expect(rect.width == 960)
        #expect(abs(rect.height - 540) < 0.001)
        #expect(abs(rect.minY - 210) < 0.001)
    }

    @Test func lockedWindowShowsOnePixelPerDisplayPixelOnRetina() {
        let locked = RenderResolution.lockedContentSize(pixelSize: CGSize(width: 2000, height: 1000),
                                                        backingScale: 2,
                                                        maxContentSize: CGSize(width: 1500, height: 900))
        #expect(locked.size == CGSize(width: 1000, height: 500))
        #expect(locked.scale == 1)
    }

    @Test func lockedWindowShrinksToFitScreenPreservingAspect() {
        let locked = RenderResolution.lockedContentSize(pixelSize: CGSize(width: 4096, height: 4096),
                                                        backingScale: 2,
                                                        maxContentSize: CGSize(width: 1440, height: 850))
        #expect(locked.size == CGSize(width: 850, height: 850))
        #expect(abs(locked.scale - 850.0 / 2048.0) < 0.0001)
    }

    @Test func lockedWindowWithoutScreenInfoUsesOneToOne() {
        let locked = RenderResolution.lockedContentSize(pixelSize: CGSize(width: 1024, height: 1024),
                                                        backingScale: 1,
                                                        maxContentSize: nil)
        #expect(locked.size == CGSize(width: 1024, height: 1024))
        #expect(locked.scale == 1)
    }

    @Test func fixedPixelSizeOnlyInFixedMode() {
        let configs = RenderConfigurations()
        #expect(configs.fixedRenderPixelSize == nil)
        configs.resolutionMode = .fixed
        configs.renderPixelWidth = 1920
        configs.renderPixelHeight = 99_999
        #expect(configs.fixedRenderPixelSize == CGSize(width: 1920, height: RenderResolution.maxPixels))
    }
}
