//
//  MetalView.swift
//  HyperobjectsMacOS
//
//  Created by Erwin Hoogerwoord on 01/01/2025.
//

import Foundation
import SwiftUI
import MetalKit

struct MetalView: NSViewRepresentable {
    @ObservedObject var rendererState: RendererState
    let currentScene: GeometriesSceneBase
    let renderConfigs: RenderConfigurations
    @ObservedObject var videoStreamManager: VideoStreamManager
    @ObservedObject var bandFieldManager: BandFieldManager
    /// Live-code overlay snapshot, composited by the renderer in burned-in mode.
    let liveCodeOverlayState: LiveCodeOverlayState?
    /// Live-coded post-process shader, run on the final image before the code overlay.
    let postProcess: PostProcessShaderManager?
    /// Drawable size (fixed or following the view) and the filter used to scale it.
    let sizing: DrawableSizing
    /// Called (async, on main) when the view's display scale or available screen space changes.
    var onViewportChange: ((RenderViewportMetrics) -> Void)? = nil
    /// Recorder that receives this view's frames, and which source they count as.
    var recorder: RenderRecorder? = nil
    var recordingSource: RecordingSource? = nil

    func makeNSView(context: Context) -> MTKView {
        let view = RenderMTKView()
        view.onViewportChange = onViewportChange
        
        guard let renderer = MetalRenderer(
            rendererState: rendererState,
            currentScene: currentScene,
            renderConfigs: renderConfigs,
            bandFieldManager: bandFieldManager) else {
            fatalError("Failed to create Metal renderer")
        }

        renderer.videoStreamManager = videoStreamManager
        renderer.liveCodeOverlayState = liveCodeOverlayState
        renderer.postProcess = postProcess
        renderer.recorder = recorder
        renderer.recordingSource = recordingSource
        
        view.device = renderer.device
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1.0)
        view.enableSetNeedsDisplay = false
        // The recorder copies the drawable on the GPU, which framebuffer-only textures forbid.
        view.framebufferOnly = false
        Self.apply(sizing, to: view)
        
        let wrapper = MetalViewWrapper(metalView: view, renderer: renderer)
        context.coordinator.wrapper = wrapper
        context.coordinator.renderer = renderer
        
        print("Start render loop")
        wrapper.startRenderLoop()
        
        return view
    }
    
    func updateNSView(_ view: MTKView, context: Context) {
        Self.apply(sizing, to: view)
        (view as? RenderMTKView)?.onViewportChange = onViewportChange
        // Only update if the scene object itself changed (e.g. scene switch),
        // not on every @Published property change.
        if context.coordinator.renderer?.currentScene !== currentScene {
            context.coordinator.renderer?.updateCurrentScene(currentScene)
        }
    }
    
    /// Fixed size: the drawable keeps its pixel size and the layer scales it into the view,
    /// aspect-fit with bars. Dynamic: the drawable follows the view's backing size.
    static func apply(_ sizing: DrawableSizing, to view: MTKView) {
        if let pixelSize = sizing.fixedPixelSize {
            view.autoResizeDrawable = false
            if view.drawableSize != pixelSize {
                view.drawableSize = pixelSize
            }
        } else if !view.autoResizeDrawable {
            view.autoResizeDrawable = true
            view.drawableSize = view.convertToBacking(view.bounds).size
        }

        view.layerContentsPlacement = .scaleProportionallyToFit
        if let layer = view.layer {
            layer.contentsGravity = .resizeAspect
            layer.magnificationFilter = sizing.filter.layerFilter
            layer.minificationFilter = sizing.filter.layerFilter
            layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }
    
    class Coordinator {
        var wrapper: MetalViewWrapper?
        var renderer: MetalRenderer?
    }
}

/// MTKView that reports its display scale and the room its window has on screen, so the
/// render view can lock the window to a fixed render resolution.
final class RenderMTKView: MTKView {
    var onViewportChange: ((RenderViewportMetrics) -> Void)?
    private var windowObservers: [NSObjectProtocol] = []
    private var lastReported: RenderViewportMetrics?

    deinit {
        windowObservers.forEach(NotificationCenter.default.removeObserver)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        if let window {
            for name in [NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification] {
                windowObservers.append(NotificationCenter.default.addObserver(
                    forName: name, object: window, queue: .main
                ) { [weak self] _ in self?.reportViewport() })
            }
        }
        reportViewport()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        reportViewport()
    }

    private func reportViewport() {
        guard let window else { return }
        var maxContent: CGSize?
        if let screen = window.screen {
            let frame = window.frame
            let content = window.contentRect(forFrameRect: frame)
            let visible = screen.visibleFrame.size
            maxContent = CGSize(width: visible.width - (frame.width - content.width),
                                height: visible.height - (frame.height - content.height))
        }
        let metrics = RenderViewportMetrics(backingScale: window.backingScaleFactor,
                                            maxContentSize: maxContent)
        guard metrics != lastReported else { return }
        lastReported = metrics
        // Async: this can run while SwiftUI is mounting the view.
        DispatchQueue.main.async { [weak self] in
            self?.onViewportChange?(metrics)
        }
    }
}
