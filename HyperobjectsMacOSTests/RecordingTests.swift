//
//  RecordingTests.swift
//  HyperobjectsMacOSTests
//

import Testing
import Foundation
import AVFoundation
import CoreVideo
@testable import HyperobjectsMacOS

struct RecordingHelpersTests {

    @Test func videoSizeIsRoundedDownToEvenNumbers() {
        let size = RecordingHelpers.evenVideoSize(CGSize(width: 1001, height: 777))
        #expect(size.width == 1000)
        #expect(size.height == 776)
    }

    @Test func emptyLengthRecordsUntilStopped() {
        #expect(RecordingHelpers.parseDuration("  ") == .success(nil))
    }

    @Test func lengthAcceptsSecondsAndClockNotation() {
        #expect(RecordingHelpers.parseDuration("90") == .success(90))
        #expect(RecordingHelpers.parseDuration("2.5") == .success(2.5))
        #expect(RecordingHelpers.parseDuration("1:30") == .success(90))
        #expect(RecordingHelpers.parseDuration("1:02:03") == .success(3723))
    }

    @Test func invalidLengthsAreRejected() {
        #expect(RecordingHelpers.parseDuration("abc") == .failure(.invalid))
        #expect(RecordingHelpers.parseDuration("0") == .failure(.invalid))
        #expect(RecordingHelpers.parseDuration("1:75") == .failure(.invalid))
        #expect(RecordingHelpers.parseDuration("-5") == .failure(.invalid))
        #expect(RecordingHelpers.parseDuration("1:2:3:4") == .failure(.invalid))
    }

    @Test func durationIsFormattedAsClock() {
        #expect(RecordingHelpers.formatDuration(65.9) == "1:05")
        #expect(RecordingHelpers.formatDuration(3723) == "1:02:03")
    }

    @Test func fileNameContainsSceneDateAndExtension() {
        var components = DateComponents()
        components.year = 2026; components.month = 11; components.day = 30
        components.hour = 14; components.minute = 5; components.second = 12
        let date = Calendar.current.date(from: components)!
        #expect(RecordingHelpers.fileName(sceneName: "Cube scene/1", date: date, format: .hevc)
                == "Hyperobjects_Cube-scene-1_2026-11-30_14-05-12.mov")
        #expect(RecordingHelpers.fileName(sceneName: "Cube", date: date, format: .h264).hasSuffix(".mp4"))
    }

    @Test func h264RejectsSizesAboveItsLimit() {
        #expect(RecordingHelpers.validate(width: 4096, height: 4096, format: .h264) == nil)
        #expect(RecordingHelpers.validate(width: 4098, height: 2000, format: .h264) != nil)
        #expect(RecordingHelpers.validate(width: 8192, height: 8192, format: .hevc) == nil)
    }
}

struct FrameGateTests {

    @Test func fastRendererIsThinnedToRecordingRate() {
        var gate = FrameGate(fps: 60)
        // 240 fps renderer for one second.
        var accepted = 0
        for frame in 0..<240 where gate.accept(Double(frame) / 240) { accepted += 1 }
        #expect(accepted >= 59 && accepted <= 61)
    }

    @Test func rendererAtRecordingRateKeepsEveryFrameDespiteJitter() {
        var gate = FrameGate(fps: 60)
        let times = (0..<60).map { Double($0) / 60 + ($0.isMultiple(of: 2) ? 0.001 : -0.001) }
        var accepted = 0
        for time in times where gate.accept(time) { accepted += 1 }
        #expect(accepted == times.count)
    }

    @Test func stallRestartsScheduleInsteadOfBursting() {
        var gate = FrameGate(fps: 30)
        let results = [0, 1.0, 1.0 + 0.004, 1.0 + 1.0 / 30].map { gate.accept($0) }
        // First frame, the frame after a one second stall, no burst of catch-up frames,
        // then the regular schedule again.
        #expect(results == [true, true, false, true])
    }
}

struct RecordingWriterTests {

    private func makeFrame(pool: CVPixelBufferPool, shade: UInt8) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), Int32(shade), CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    /// Real-time inputs refuse frames while the encoder warms up; a live recording counts those
    /// as dropped, the tests wait instead.
    private func waitUntilReady(_ writer: RecordingWriter) async throws {
        for _ in 0..<500 where !writer.isReadyForVideo {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    @Test func writesVideoAndAudioTracksOfExpectedLength() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("recording-test-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }

        let sampleRate = 48_000.0
        let writer = try RecordingWriter(url: url, format: .hevc, width: 320, height: 240, fps: 30,
                                         maxDuration: nil, audio: (sampleRate, 2))
        let pool = try #require(writer.pixelBufferPool)

        // One second: 30 frames and 1 s of a 440 Hz tone in 1024-sample chunks.
        let chunk = 1024
        let tone = (0..<Int(sampleRate)).map { Float(sin(2 * .pi * 440 * Double($0) / sampleRate)) * 0.5 }
        for frame in 0..<30 {
            try await waitUntilReady(writer)
            let pixels = try #require(makeFrame(pool: pool, shade: UInt8(frame * 8)))
            writer.queue.sync { writer.appendVideo(pixels, time: Double(frame) / 30) }
            let first = frame * Int(sampleRate) / 30
            let last = (frame + 1) * Int(sampleRate) / 30
            var start = first
            while start < last {
                let count = min(chunk, last - start)
                let plane = Array(tone[start..<start + count])
                writer.queue.sync { writer.appendAudio([plane, plane], frameCount: count, time: Double(start) / sampleRate) }
                start += count
            }
            // Give the real-time inputs a moment, like a live recording would.
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        let result: Result<URL, Error> = await withCheckedContinuation { continuation in
            writer.queue.async { writer.finish { continuation.resume(returning: $0) } }
        }
        _ = try result.get()

        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - 1.0) < 0.05)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(videoTracks.count == 1)
        #expect(audioTracks.count == 1)
        let size = try await videoTracks[0].load(.naturalSize)
        #expect(size == CGSize(width: 320, height: 240))
    }

    @Test func durationLimitCutsFramesAfterIt() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("recording-limit-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }

        let writer = try RecordingWriter(url: url, format: .h264, width: 160, height: 120, fps: 30,
                                         maxDuration: 0.5, audio: nil)
        let pool = try #require(writer.pixelBufferPool)
        for frame in 0..<30 {
            try await waitUntilReady(writer)
            let pixels = try #require(makeFrame(pool: pool, shade: 128))
            writer.queue.sync { writer.appendVideo(pixels, time: Double(frame) / 30) }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let result: Result<URL, Error> = await withCheckedContinuation { continuation in
            writer.queue.async { writer.finish { continuation.resume(returning: $0) } }
        }
        _ = try result.get()

        let duration = try await AVURLAsset(url: url).load(.duration).seconds
        #expect(abs(duration - 0.5) < 0.05)
        #expect(writer.droppedFrames == 0)
    }

    @Test func finishingWithoutFramesRemovesTheFile() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("recording-empty-\(UUID().uuidString).mov")
        let writer = try RecordingWriter(url: url, format: .hevc, width: 160, height: 120, fps: 30,
                                         maxDuration: nil, audio: nil)
        let result: Result<URL, Error> = await withCheckedContinuation { continuation in
            writer.queue.async { writer.finish { continuation.resume(returning: $0) } }
        }
        #expect(throws: RecordingError.self) { try result.get() }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
