//
//  RecordingWriter.swift
//  HyperobjectsMacOS
//
//  AVAssetWriter wrapper for one recording: a video track fed with BGRA pixel buffers and an
//  optional audio track fed with input chunks. Times are seconds relative to the first video
//  frame. All appends and `finish` must run on `queue`.
//

import Foundation
import AVFoundation
import CoreVideo

enum RecordingError: LocalizedError {
    case cannotAddInput(String)
    case cannotStart(String)
    case noFrames

    var errorDescription: String? {
        switch self {
        case .cannotAddInput(let what): return "The recording could not add its \(what) track."
        case .cannotStart(let reason): return "The recording could not start: \(reason)"
        case .noFrames: return "No frames were recorded, so no file was written."
        }
    }
}

final class RecordingWriter {
    let url: URL
    let width: Int
    let height: Int
    let fps: Int
    /// Frames and audio at or past this time are not written (nil = no limit).
    let maxDuration: TimeInterval?
    let queue = DispatchQueue(label: "hyperobjects.recording.writer", qos: .userInitiated)

    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audioInput: AVAssetWriterInput?
    private let audioFormat: AVAudioFormat?

    // Queue-confined state.
    private var finished = false
    private(set) var lastVideoTime: TimeInterval = -1
    private(set) var videoFramesWritten = 0
    private(set) var droppedFrames = 0
    private var audioAnchorSample: Int64?
    private var audioSamplesWritten: Int64 = 0

    init(url: URL,
         format: RecordingFormat,
         width: Int,
         height: Int,
         fps: Int,
         maxDuration: TimeInterval?,
         audio: (sampleRate: Double, channels: Int)?) throws {
        self.url = url
        self.width = width
        self.height = height
        self.fps = fps
        self.maxDuration = maxDuration

        writer = try AVAssetWriter(outputURL: url, fileType: format.fileType)
        // Write the movie in fragments, so a crash still leaves a playable file.
        writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)

        var videoSettings = format.videoSettings(width: width, height: height, fps: fps)
        videoSettings[AVVideoColorPropertiesKey] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ])
        guard writer.canAdd(videoInput) else { throw RecordingError.cannotAddInput("video") }
        writer.add(videoInput)

        if let audio,
           let format32 = AVAudioFormat(standardFormatWithSampleRate: audio.sampleRate,
                                        channels: AVAudioChannelCount(audio.channels)) {
            let input = AVAssetWriterInput(mediaType: .audio,
                                           outputSettings: format.audioSettings(sampleRate: audio.sampleRate,
                                                                                channels: audio.channels),
                                           sourceFormatHint: format32.formatDescription)
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw RecordingError.cannotAddInput("audio") }
            writer.add(input)
            audioInput = input
            audioFormat = format32
        } else {
            audioInput = nil
            audioFormat = nil
        }

        guard writer.startWriting() else {
            throw RecordingError.cannotStart(writer.error?.localizedDescription ?? "unknown error")
        }
        writer.startSession(atSourceTime: .zero)
    }

    var hasAudio: Bool { audioInput != nil }

    /// Pool the writer recycles pixel buffers from (any thread).
    var pixelBufferPool: CVPixelBufferPool? { adaptor.pixelBufferPool }

    /// Whether the encoder takes another frame right now (any thread).
    var isReadyForVideo: Bool { videoInput.isReadyForMoreMediaData }

    // MARK: Queue-confined

    func countDroppedFrame() {
        droppedFrames += 1
    }

    /// Appends a frame at `time` seconds. Frames out of order, past the limit, or arriving
    /// after `finish` are dropped.
    func appendVideo(_ pixelBuffer: CVPixelBuffer, time: TimeInterval) {
        guard !finished, time > lastVideoTime else { return }
        if let maxDuration, time >= maxDuration { return }
        guard videoInput.isReadyForMoreMediaData,
              adaptor.append(pixelBuffer, withPresentationTime: CMTime(seconds: time, preferredTimescale: 90_000)) else {
            droppedFrames += 1
            return
        }
        lastVideoTime = time
        videoFramesWritten += 1
    }

    /// Appends planar Float32 audio whose first sample plays at `time` seconds. Audio runs on
    /// its own sample clock from the first chunk, re-anchoring only after a gap (dropout).
    func appendAudio(_ planes: [[Float]], frameCount: Int, time: TimeInterval) {
        guard !finished, let audioInput, let audioFormat, frameCount > 0 else { return }
        let sampleRate = audioFormat.sampleRate
        var startSample = Int64((time * sampleRate).rounded())
        var skip = 0
        if startSample < 0 {
            // Partly before the first video frame: keep only the part after it.
            skip = Int(-startSample)
            startSample = 0
            guard skip < frameCount else { return }
        }

        if let anchor = audioAnchorSample {
            let expected = anchor + audioSamplesWritten
            if abs(startSample - expected) > Int64(sampleRate * 0.1) {
                audioAnchorSample = startSample
                audioSamplesWritten = 0
            } else {
                startSample = expected
            }
        } else {
            audioAnchorSample = startSample
        }

        var count = frameCount - skip
        if let maxDuration {
            let limit = Int64(maxDuration * sampleRate)
            if startSample >= limit { return }
            count = min(count, Int(limit - startSample))
        }

        guard audioInput.isReadyForMoreMediaData,
              let buffer = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: AVAudioFrameCount(count)),
              let channelData = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        for channel in 0..<Int(audioFormat.channelCount) {
            let plane = planes[min(channel, planes.count - 1)]
            plane.withUnsafeBufferPointer { source in
                channelData[channel].update(from: source.baseAddress! + skip, count: count)
            }
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: CMTime(value: startSample, timescale: CMTimeScale(sampleRate)),
            decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: kCFAllocatorDefault,
                                   dataBuffer: nil,
                                   dataReady: false,
                                   makeDataReadyCallback: nil,
                                   refcon: nil,
                                   formatDescription: audioFormat.formatDescription,
                                   sampleCount: count,
                                   sampleTimingEntryCount: 1,
                                   sampleTimingArray: &timing,
                                   sampleSizeEntryCount: 0,
                                   sampleSizeArray: nil,
                                   sampleBufferOut: &sampleBuffer) == noErr,
              let sampleBuffer,
              CMSampleBufferSetDataBufferFromAudioBufferList(sampleBuffer,
                                                             blockBufferAllocator: kCFAllocatorDefault,
                                                             blockBufferMemoryAllocator: kCFAllocatorDefault,
                                                             flags: 0,
                                                             bufferList: buffer.audioBufferList) == noErr else { return }
        if audioInput.append(sampleBuffer) {
            audioSamplesWritten += Int64(count)
        }
    }

    /// Ends the movie after the last frame (or at the duration limit) and closes the file.
    func finish(completion: @escaping (Result<URL, Error>) -> Void) {
        guard !finished else { return }
        finished = true
        guard videoFramesWritten > 0 else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            completion(.failure(RecordingError.noFrames))
            return
        }
        var end = lastVideoTime + 1.0 / Double(fps)
        if let maxDuration { end = min(end, maxDuration) }
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: end, preferredTimescale: 90_000))
        writer.finishWriting { [writer, url] in
            if writer.status == .completed {
                completion(.success(url))
            } else {
                completion(.failure(writer.error ?? RecordingError.cannotStart("writing failed")))
            }
        }
    }
}
