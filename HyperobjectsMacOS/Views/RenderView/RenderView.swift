//
//  RenderView.swift
//  HyperobjectsMacOS
//
//  Created by Erwin Hoogerwoord on 12/10/2024.
//

import SwiftUI

struct RenderView: View {
    /// Which render window this is (its code overlay is editable or read-only per window,
    /// RenderConfigurations.isCodeEditable(in:)).
    var codeOverlayRole: CodeOverlayRole = .none
    @EnvironmentObject var currentScene: GeometriesSceneBase
    @EnvironmentObject var renderConfigs: RenderConfigurations
    @EnvironmentObject var videoStreamManager: VideoStreamManager
    @EnvironmentObject var bandFieldManager: BandFieldManager
    // Plain environment references (not @EnvironmentObject), so keystrokes in the editor don't
    // re-run RenderView.body; only LiveCodeOverlay observes the session. nil = no overlay.
    @Environment(\.liveCodeWorkspace) private var liveCodeWorkspace
    @Environment(\.postProcessManager) private var postProcessManager
    @Environment(\.renderRecorder) private var recorder
    @StateObject private var rendererState = RendererState()
    @StateObject private var geometryVM = SceneGeometryViewModel()
    @State private var viewport: RenderViewportMetrics?
    @State private var viewSize: CGSize = .zero
    @State private var renderPoints: Bool = false
    @State private var renderLines: Bool = false

    /// Window size when locked to a fixed resolution (nil = freely resizable).
    private var lockedLayout: (size: CGSize, scale: CGFloat)? {
        guard renderConfigs.lockWindowToResolution,
              let pixelSize = renderConfigs.fixedRenderPixelSize,
              let viewport else { return nil }
        return RenderResolution.lockedContentSize(pixelSize: pixelSize,
                                                  backingScale: viewport.backingScale,
                                                  maxContentSize: viewport.maxContentSize)
    }

    private var recordingSource: RecordingSource? {
        switch codeOverlayRole {
        case .main: return .main
        case .secondary: return .secondary
        case .none: return nil
        }
    }

    private var statusKey: String {
        switch codeOverlayRole {
        case .main: return "Main"
        case .secondary: return "Secondary"
        case .none: return "Render"
        }
    }

    /// e.g. "2048×2048 px fixed, shown at 50%".
    private var resolutionStatus: String {
        let scale = viewport?.backingScale ?? 1
        guard let pixelSize = renderConfigs.fixedRenderPixelSize else {
            return "\(Int(viewSize.width * scale))×\(Int(viewSize.height * scale)) px (window)"
        }
        let size = "\(Int(pixelSize.width))×\(Int(pixelSize.height)) px"
        let shown = RenderResolution.aspectFitRect(content: pixelSize, in: viewSize).width * scale / pixelSize.width
        let percent = "\(Int((shown * 100).rounded()))%"
        if renderConfigs.lockWindowToResolution {
            if let lockedLayout, lockedLayout.scale < 0.999 {
                return "\(size) locked, shown at \(percent): 1:1 does not fit on this screen"
            }
            return "\(size) locked, shown at \(percent)"
        }
        return "\(size) fixed, shown at \(percent)"
    }

    var body: some View {
        let locked = lockedLayout
        ZStack(alignment: .topLeading) {
            MetalView(
                rendererState: rendererState,
                currentScene: currentScene,
                renderConfigs: renderConfigs,
                videoStreamManager: videoStreamManager,
                bandFieldManager: bandFieldManager,
                // This window's own burned-in code (laid out at this window's size).
                liveCodeOverlayState: liveCodeWorkspace?.windowOverlay(for: codeOverlayRole)?.state,
                postProcess: postProcessManager,
                sizing: DrawableSizing(fixedPixelSize: renderConfigs.fixedRenderPixelSize,
                                       filter: renderConfigs.renderScalingFilter),
                onViewportChange: { viewport = $0 },
                recorder: recorder,
                recordingSource: recordingSource
            )
            .frame(minWidth: locked == nil ? 300 : nil, minHeight: locked == nil ? 300 : nil)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { viewSize = $0 }


            if renderConfigs.showSquareBounds {
                GeometryReader { geometry in
                    // Inside the rendered image, not the bars around a fixed resolution.
                    let image = renderConfigs.fixedRenderPixelSize.map {
                        RenderResolution.aspectFitRect(content: $0, in: geometry.size).size
                    } ?? geometry.size
                    let size = min(image.width, image.height)
                    Rectangle()
                        .stroke(Color.yellow, lineWidth: 1)
                        .frame(width: size, height: size)
                        .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                }
            }

            // Out of the way of the code in a window where it can be edited.
            if renderConfigs.showOverlay
                && !(renderConfigs.showCodeOverlay && renderConfigs.isCodeEditable(in: codeOverlayRole)) {
                VStack(alignment: .leading) {
                    Text("RENDER VIEW").fontWeight(.bold)
                    HStack {
                        Text("Current scene:")
                        Text("\(currentScene.name)").fontWeight(.bold)
                    }
                    Text("geometries count: \(geometryVM.geometries.count)")
                    Text("resolution: \(resolutionStatus)")


                    FrameMetricsView(
                        timingManager: rendererState.frameTimingManager
                    )
                    RenderStageMetricsView(rendererState: rendererState)

                }.padding(8)
            }

            // Both windows edit the same buffer, each laid out at its own size. In burned-in
            // mode the editor is an invisible layout (and, when editable, input) surface and
            // this window's renderer draws the code from it.
            if let liveCodeWorkspace, renderConfigs.showCodeOverlay && codeOverlayRole != .none {
                let target = renderConfigs.activeCodeTarget
                LiveCodeOverlay(
                    session: liveCodeWorkspace.session(for: target),
                    role: codeOverlayRole,
                    isEditable: renderConfigs.isCodeEditable(in: codeOverlayRole),
                    output: renderConfigs.codeOverlayOutput,
                    features: LiveCodeOverlayFeatures(
                        lineNumbers: renderConfigs.showCodeLineNumbers,
                        // Shader: the console panel shows the compile / test-run report.
                        console: renderConfigs.showCodeConsole,
                        // The readout shows the JS inputState.
                        inputReadout: renderConfigs.showCodeInputReadout && target == .javascript
                    ),
                    windowOverlay: liveCodeWorkspace.windowOverlay(for: codeOverlayRole)
                )
                // A new editor (NSTextView + coordinator) per target: the coordinator is bound
                // to its session.
                .id(target)
            }

            // Recording indicator: main window only, screen only (never in the recording).
            if let recorder, codeOverlayRole == .main {
                RecordingIndicator(recorder: recorder)
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .allowsHitTesting(false)
            }

            // Audio envelope preview, top right of the rendered image. Main and secondary
            // window each have their own toggle. Screen only (not in Syphon or recordings).
            // Drawn by layers on a timer, so it adds no SwiftUI updates.
            if AudioEnvelopePreviewPlacement.isShown(
                role: codeOverlayRole,
                inMainWindow: renderConfigs.showAudioEnvelopePreview,
                inSecondaryWindow: renderConfigs.showAudioEnvelopePreviewInSecondaryWindow) {
                GeometryReader { geometry in
                    let frame = AudioEnvelopePreviewPlacement.frame(
                        in: geometry.size, renderPixelSize: renderConfigs.fixedRenderPixelSize)
                    AudioEnvelopePreview(scene: currentScene)
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                }
                .allowsHitTesting(false)
            }
        }
        .frame(width: locked?.size.width, height: locked?.size.height)
        .font(myFont)
        .onAppear { geometryVM.bind(to: currentScene) }
        .onChange(of: resolutionStatus, initial: true) { _, status in
            renderConfigs.resolutionStatus[statusKey] = status
        }
        .onDisappear { renderConfigs.resolutionStatus[statusKey] = nil }
        .onChange(of: ObjectIdentifier(currentScene)) { _, _ in
            geometryVM.bind(to: currentScene)
        }
    }
}
//
//#Preview {
//    var currentScene = generateGeometrySceneCircle()
//    RenderView().environmentObject(currentScene)
//}
