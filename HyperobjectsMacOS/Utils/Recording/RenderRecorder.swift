//
//  RenderRecorder.swift
//  HyperobjectsMacOS
//
//  Records one render view (the frame that is also published to Syphon) together with the
//  audio input to a movie file, in real time. The renderer hands every finished frame to
//  `renderedFrame`; the recorder keeps frames at the chosen rate and copies them on the GPU
//  into the encoder's pixel buffers, so the render loop never waits on encoding.
//

import Foundation
import AppKit
import AVFoundation
import Metal
import MetalPerformanceShaders
import CoreVideo
import os
import SwiftUI

final class RenderRecorder: ObservableObject {
    enum State: Equatable {
        case idle
        case recording
        case finishing
    }

    @Published var settings = RecordingSettings()
    /// Length field as typed ("90", "1:30"); empty = until stopped.
    @Published var durationText: String = ""
    @Published private(set) var state: State = .idle
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var droppedFrames = 0
    @Published private(set) var currentFileURL: URL?
    @Published private(set) var lastRecordingURL: URL?
    @Published private(set) var errorMessage: String?
    @Published private(set) var outputFolder: URL
    @Published private(set) var usesCustomFolder: Bool

    /// Set by the app once the audio input is set up (main thread).
    var audioTap: AudioRecordingTap?

    private static let folderBookmarkKey = "recordingFolderBookmark"

    // Shared with the render threads.
    private let lock = NSLock()
    private var session: CaptureSession?
    private var sourceSizes: [RecordingSource: (size: CGSize, time: TimeInterval)] = [:]

    // Main thread.
    private var uiTimer: Timer?
    private var accessedFolder: URL?

    init() {
        if let custom = Self.resolveBookmarkedFolder() {
            outputFolder = custom
            usesCustomFolder = true
        } else {
            outputFolder = Self.defaultFolder
            usesCustomFolder = false
        }
    }

    // MARK: Folder

    /// ~/Movies/Hyperobjects (the real home folder, not the sandbox container).
    static var defaultFolder: URL {
        let home = getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_dir) }
            ?? NSHomeDirectory()
        return URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("Movies", isDirectory: true)
            .appendingPathComponent("Hyperobjects", isDirectory: true)
    }

    private static func resolveBookmarkedFolder() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: folderBookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data,
                                 options: .withSecurityScope,
                                 relativeTo: nil,
                                 bookmarkDataIsStale: &stale) else {
            UserDefaults.standard.removeObject(forKey: folderBookmarkKey)
            return nil
        }
        if stale, let fresh = try? url.bookmarkData(options: .withSecurityScope) {
            UserDefaults.standard.set(fresh, forKey: folderBookmarkKey)
        }
        return url
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Use Folder"
        panel.message = "Choose where recordings are saved"
        panel.directoryURL = outputFolder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let bookmark = try url.bookmarkData(options: .withSecurityScope)
            UserDefaults.standard.set(bookmark, forKey: Self.folderBookmarkKey)
            outputFolder = url
            usesCustomFolder = true
            errorMessage = nil
        } catch {
            errorMessage = "Could not remember that folder: \(error.localizedDescription)"
        }
    }

    func useDefaultFolder() {
        UserDefaults.standard.removeObject(forKey: Self.folderBookmarkKey)
        outputFolder = Self.defaultFolder
        usesCustomFolder = false
    }

    func revealLastRecording() {
        guard let url = lastRecordingURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: Start / stop (main thread)

    func toggle(sceneName: String) {
        switch state {
        case .idle: start(sceneName: sceneName)
        case .recording: stop()
        case .finishing: break
        }
    }

    func start(sceneName: String) {
        guard state == .idle else { return }
        errorMessage = nil

        let duration: TimeInterval?
        switch RecordingHelpers.parseDuration(durationText) {
        case .success(let value): duration = value
        case .failure:
            errorMessage = "Length \"\(durationText)\" is not a duration. Use seconds (90) or m:ss (1:30), or leave it empty."
            return
        }

        let settings = self.settings
        lock.lock()
        let reported = sourceSizes[settings.source]
        lock.unlock()
        guard let reported, CACurrentMediaTime() - reported.time < 1 else {
            errorMessage = "The \(settings.source.rawValue.lowercased()) is not open, so there is nothing to record."
            return
        }
        let (width, height) = RecordingHelpers.evenVideoSize(reported.size)
        if let problem = RecordingHelpers.validate(width: width, height: height, format: settings.format) {
            errorMessage = problem
            return
        }

        // Folder: custom folders need their security scope for the whole recording.
        let folder = outputFolder
        if usesCustomFolder {
            accessedFolder = folder.startAccessingSecurityScopedResource() ? folder : nil
        }
        let url: URL
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            url = Self.uniqueURL(in: folder,
                                 name: RecordingHelpers.fileName(sceneName: sceneName, date: Date(), format: settings.format))
        } catch {
            endFolderAccess()
            errorMessage = "Cannot write to \(folder.path): \(error.localizedDescription)"
            return
        }

        var audio: (sampleRate: Double, channels: Int)?
        if settings.includeAudio {
            if let audioTap {
                audio = (audioTap.sampleRate, audioTap.channels)
            } else {
                errorMessage = "Audio input is not running; recording video only."
            }
        }

        let writer: RecordingWriter
        do {
            writer = try RecordingWriter(url: url,
                                         format: settings.format,
                                         width: width,
                                         height: height,
                                         fps: settings.fps,
                                         maxDuration: duration,
                                         audio: audio)
        } catch {
            endFolderAccess()
            errorMessage = error.localizedDescription
            return
        }

        let newSession = CaptureSession(writer: writer,
                                        source: settings.source,
                                        fps: settings.fps,
                                        duration: duration,
                                        audioTap: writer.hasAudio ? audioTap : nil,
                                        onLimitReached: { [weak self] in
                                            DispatchQueue.main.async { self?.stop() }
                                        })
        lock.lock()
        session = newSession
        lock.unlock()

        currentFileURL = url
        elapsed = 0
        droppedFrames = 0
        state = .recording
        uiTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.refreshProgress()
        }
    }

    func stop() {
        guard state == .recording else { return }
        lock.lock()
        let ending = session
        session = nil
        lock.unlock()
        guard let ending else { state = .idle; return }

        state = .finishing
        ending.finish { [weak self] result, dropped in
            DispatchQueue.main.async {
                guard let self else { return }
                self.uiTimer?.invalidate()
                self.uiTimer = nil
                self.droppedFrames = dropped
                self.endFolderAccess()
                self.currentFileURL = nil
                switch result {
                case .success(let url):
                    self.lastRecordingURL = url
                case .failure(let error):
                    self.errorMessage = error.localizedDescription
                }
                self.state = .idle
            }
        }
    }

    private func refreshProgress() {
        lock.lock()
        let current = session
        lock.unlock()
        guard let current else { return }
        let progress = current.progress()
        elapsed = progress.elapsed
        droppedFrames = progress.dropped
    }

    private func endFolderAccess() {
        accessedFolder?.stopAccessingSecurityScopedResource()
        accessedFolder = nil
    }

    private static func uniqueURL(in folder: URL, name: String) -> URL {
        var url = folder.appendingPathComponent(name)
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var index = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base)-\(index).\(ext)")
            index += 1
        }
        return url
    }

    // MARK: Render thread

    /// Called by every renderer for every finished frame, before `commandBuffer` is committed.
    func renderedFrame(source: RecordingSource, texture: MTLTexture, commandBuffer: MTLCommandBuffer) {
        let now = CACurrentMediaTime()
        lock.lock()
        sourceSizes[source] = (CGSize(width: texture.width, height: texture.height), now)
        let active = session
        lock.unlock()
        guard let active, active.source == source else { return }
        active.capture(texture: texture, commandBuffer: commandBuffer, hostTime: now)
    }
}

/// One recording in progress. `capture` runs on the source renderer's thread; writer work runs
/// on the writer's queue.
private final class CaptureSession {
    let writer: RecordingWriter
    let source: RecordingSource
    let duration: TimeInterval?
    private let audioTap: AudioRecordingTap?
    private let onLimitReached: () -> Void

    // Render thread only.
    private var gate: FrameGate
    private var textureCache: CVMetalTextureCache?
    private var scaler: MPSImageBilinearScale?
    private var limitReported = false

    /// Host time of the first recorded frame: time zero of the movie (written on the render
    /// thread, read by the audio drain).
    private let startHostTime = OSAllocatedUnfairLock<TimeInterval?>(initialState: nil)
    /// Frames encoded on the GPU but not yet handed to the writer.
    private let inFlight = DispatchGroup()
    private var audioTimer: DispatchSourceTimer?

    init(writer: RecordingWriter,
         source: RecordingSource,
         fps: Int,
         duration: TimeInterval?,
         audioTap: AudioRecordingTap?,
         onLimitReached: @escaping () -> Void) {
        self.writer = writer
        self.source = source
        self.duration = duration
        self.audioTap = audioTap
        self.onLimitReached = onLimitReached
        gate = FrameGate(fps: fps)

        if let audioTap {
            audioTap.arm()
            let timer = DispatchSource.makeTimerSource(queue: writer.queue)
            timer.schedule(deadline: .now() + 0.02, repeating: 0.02)
            timer.setEventHandler { [weak self] in self?.drainAudio() }
            timer.resume()
            audioTimer = timer
        }
    }

    func capture(texture: MTLTexture, commandBuffer: MTLCommandBuffer, hostTime: TimeInterval) {
        let start = startHostTime.withLock { value -> TimeInterval in
            if let value { return value }
            value = hostTime
            return hostTime
        }
        let time = hostTime - start
        if let duration, time >= duration {
            if !limitReported {
                limitReported = true
                onLimitReached()
            }
            return
        }
        guard gate.accept(time) else { return }

        guard writer.isReadyForVideo,
              let pool = writer.pixelBufferPool,
              let (pixelBuffer, cvTexture, target) = makeTarget(pool: pool, device: texture.device) else {
            writer.queue.async { [writer] in writer.countDroppedFrame() }
            return
        }
        guard encodeCopy(from: texture, to: target, commandBuffer: commandBuffer) else {
            writer.queue.async { [writer] in writer.countDroppedFrame() }
            return
        }

        inFlight.enter()
        commandBuffer.addCompletedHandler { [writer, inFlight] _ in
            writer.queue.async {
                withExtendedLifetime(cvTexture) {
                    writer.appendVideo(pixelBuffer, time: time)
                }
                inFlight.leave()
            }
        }
    }

    private func makeTarget(pool: CVPixelBufferPool, device: MTLDevice) -> (CVPixelBuffer, CVMetalTexture, MTLTexture)? {
        if textureCache == nil {
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        }
        guard let textureCache else { return nil }
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer else { return nil }
        let usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]
        let attributes = [kCVMetalTextureUsage: usage.rawValue] as CFDictionary
        var cvTexture: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pixelBuffer, attributes,
                                                        .bgra8Unorm,
                                                        CVPixelBufferGetWidth(pixelBuffer),
                                                        CVPixelBufferGetHeight(pixelBuffer),
                                                        0, &cvTexture) == kCVReturnSuccess,
              let cvTexture,
              let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
        return (pixelBuffer, cvTexture, texture)
    }

    /// Same size (within the 1 px lost to even rounding): plain GPU copy. Otherwise (the window
    /// was resized while recording): clear to black and scale aspect-fit.
    private func encodeCopy(from source: MTLTexture, to target: MTLTexture, commandBuffer: MTLCommandBuffer) -> Bool {
        let sameSize = abs(source.width - target.width) <= 1 && abs(source.height - target.height) <= 1
        if sameSize && source.pixelFormat == target.pixelFormat {
            guard let blit = commandBuffer.makeBlitCommandEncoder() else { return false }
            blit.copy(from: source, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: min(source.width, target.width),
                                          height: min(source.height, target.height),
                                          depth: 1),
                      to: target, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
            return true
        }

        let clear = MTLRenderPassDescriptor()
        clear.colorAttachments[0].texture = target
        clear.colorAttachments[0].loadAction = .clear
        clear.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        clear.colorAttachments[0].storeAction = .store
        guard let clearEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: clear) else { return false }
        clearEncoder.endEncoding()

        if scaler == nil {
            scaler = MPSImageBilinearScale(device: target.device)
        }
        guard let scaler else { return false }
        let fit = RenderResolution.aspectFitRect(content: CGSize(width: source.width, height: source.height),
                                                 in: CGSize(width: target.width, height: target.height))
        var transform = MPSScaleTransform(scaleX: Double(fit.width) / Double(source.width),
                                          scaleY: Double(fit.height) / Double(source.height),
                                          translateX: Double(fit.minX),
                                          translateY: Double(fit.minY))
        scaler.clipRect = MTLRegion(origin: MTLOrigin(x: Int(fit.minX), y: Int(fit.minY), z: 0),
                                    size: MTLSize(width: Int(fit.width), height: Int(fit.height), depth: 1))
        withUnsafePointer(to: &transform) { pointer in
            scaler.scaleTransform = pointer
            scaler.encode(commandBuffer: commandBuffer, sourceTexture: source, destinationTexture: target)
        }
        scaler.scaleTransform = nil
        return true
    }

    /// Writer queue.
    private func drainAudio() {
        guard let audioTap else { return }
        let chunks = audioTap.drain()
        guard let start = startHostTime.withLock({ $0 }) else { return }
        for chunk in chunks {
            writer.appendAudio(chunk.samples, frameCount: chunk.frameCount, time: chunk.hostTime - start)
        }
    }

    /// Any thread (called on main). Snapshot for the UI.
    func progress() -> (elapsed: TimeInterval, dropped: Int) {
        writer.queue.sync { (max(0, writer.lastVideoTime), writer.droppedFrames) }
    }

    /// Waits for frames still on the GPU, writes the remaining audio, and closes the file.
    func finish(completion: @escaping (Result<URL, Error>, Int) -> Void) {
        inFlight.notify(queue: writer.queue) { [self] in
            audioTimer?.cancel()
            audioTimer = nil
            drainAudio()
            audioTap?.disarm()
            writer.finish { [writer] result in
                writer.queue.async { completion(result, writer.droppedFrames) }
            }
        }
    }
}

/// Non-observing environment entry: render views only pass the recorder to their renderer.
private struct RenderRecorderKey: EnvironmentKey {
    static let defaultValue: RenderRecorder? = nil
}

extension EnvironmentValues {
    var renderRecorder: RenderRecorder? {
        get { self[RenderRecorderKey.self] }
        set { self[RenderRecorderKey.self] = newValue }
    }
}
