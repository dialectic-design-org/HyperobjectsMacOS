//
//  RecordingSettings.swift
//  HyperobjectsMacOS
//
//  Settings and pure helpers for recording a render view (video + audio input) to a movie file.
//

import Foundation
import AVFoundation
import CoreGraphics

/// Codec and container of a recording.
enum RecordingFormat: String, CaseIterable, Identifiable {
    case hevc = "HEVC (H.265) .mov"
    case h264 = "H.264 .mp4"
    case proRes422 = "ProRes 422 .mov"

    var id: String { rawValue }

    var fileType: AVFileType {
        switch self {
        case .hevc, .proRes422: return .mov
        case .h264: return .mp4
        }
    }

    var fileExtension: String {
        switch self {
        case .hevc, .proRes422: return "mov"
        case .h264: return "mp4"
        }
    }

    var codec: AVVideoCodecType {
        switch self {
        case .hevc: return .hevc
        case .h264: return .h264
        case .proRes422: return .proRes422
        }
    }

    /// Largest width/height the encoder accepts (H.264 hardware encoding stops around 4096).
    var maxDimension: Int {
        switch self {
        case .h264: return 4096
        case .hevc, .proRes422: return 8192
        }
    }

    /// Compressed audio for the delivery codecs, uncompressed PCM next to ProRes.
    var usesCompressedAudio: Bool { self != .proRes422 }

    func videoSettings(width: Int, height: Int, fps: Int) -> [String: Any] {
        var settings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        switch self {
        case .hevc, .h264:
            // Line art has hard edges: give the encoder a generous budget (~0.2 bit per pixel
            // per frame for HEVC, more for H.264), capped to stay within hardware limits.
            let bitsPerPixel: Double = self == .hevc ? 0.2 : 0.3
            let bitRate = min(Double(width * height * fps) * bitsPerPixel, 400_000_000)
            settings[AVVideoCompressionPropertiesKey] = [
                AVVideoAverageBitRateKey: Int(bitRate),
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
            ]
        case .proRes422:
            break
        }
        return settings
    }

    func audioSettings(sampleRate: Double, channels: Int) -> [String: Any] {
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo
        let layoutData = Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)

        if usesCompressedAudio {
            return [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                // AAC tops out at 48 kHz; the writer resamples higher input rates.
                AVSampleRateKey: min(sampleRate, 48_000),
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: channels == 1 ? 128_000 : 256_000,
                AVChannelLayoutKey: layoutData,
            ]
        }
        return [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVChannelLayoutKey: layoutData,
        ]
    }
}

/// Which render window is recorded.
enum RecordingSource: String, CaseIterable, Identifiable {
    case main = "Main render window"
    case secondary = "Secondary render window"

    var id: String { rawValue }
}

struct RecordingSettings: Equatable {
    var format: RecordingFormat = .hevc
    var fps: Int = 60
    /// nil = record until stopped.
    var duration: TimeInterval?
    var includeAudio: Bool = true
    var source: RecordingSource = .main
}

enum RecordingHelpers {
    static let frameRates = [30, 60]

    /// Video codecs need even dimensions (4:2:0 chroma); rounds down, at least 2.
    static func evenVideoSize(_ size: CGSize) -> (width: Int, height: Int) {
        let w = max(2, Int(size.width) & ~1)
        let h = max(2, Int(size.height) & ~1)
        return (w, h)
    }

    /// Parses "90", "90.5", "1:30" or "1:02:03" into seconds. Empty = nil (no limit).
    /// Returns .failure for text that is not a positive duration.
    static func parseDuration(_ text: String) -> Result<TimeInterval?, DurationParseError> {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return .success(nil) }
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 3 else { return .failure(.invalid) }
        var seconds: TimeInterval = 0
        for (index, part) in parts.enumerated() {
            guard let value = Double(part), value >= 0, value.isFinite else { return .failure(.invalid) }
            // Minutes and seconds after a colon must stay below 60.
            if index > 0 && value >= 60 { return .failure(.invalid) }
            seconds = seconds * 60 + value
        }
        guard seconds > 0 else { return .failure(.invalid) }
        return .success(seconds)
    }

    enum DurationParseError: Error, Equatable { case invalid }

    /// "1:05" for 65 s, "1:01:05" past an hour.
    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600, m = (total / 60) % 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// "Hyperobjects_Cube_2026-11-30_14-05-12.mov". Characters that are awkward in file names
    /// are replaced with "-".
    static func fileName(sceneName: String, date: Date, format: RecordingFormat) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let safeScene = String(sceneName.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        let scene = safeScene.isEmpty ? "Scene" : safeScene
        return "Hyperobjects_\(scene)_\(formatter.string(from: date)).\(format.fileExtension)"
    }

    /// Error text when the size cannot be encoded in this format, nil when it can.
    static func validate(width: Int, height: Int, format: RecordingFormat) -> String? {
        if max(width, height) > format.maxDimension {
            return "\(width)×\(height) is too large for \(format.rawValue) (max \(format.maxDimension) px). Use HEVC or ProRes, or a smaller resolution."
        }
        return nil
    }
}

/// Picks which rendered frames go into the recording: the renderer runs at up to 240 fps,
/// the recording at a fixed rate. Frames carry their real timestamps.
struct FrameGate {
    let interval: TimeInterval
    private var nextTime: TimeInterval?

    init(fps: Int) {
        interval = 1.0 / Double(max(fps, 1))
    }

    /// True if a frame rendered at `time` (seconds) should be recorded.
    mutating func accept(_ time: TimeInterval) -> Bool {
        guard let next = nextTime else {
            nextTime = time + interval
            return true
        }
        // Small tolerance so a renderer running at exactly the recording rate is not
        // dropped by timing jitter.
        guard time >= next - interval * 0.25 else { return false }
        // Fell more than a frame behind (e.g. a stall): restart the schedule from now.
        nextTime = time > next + interval ? time + interval : next + interval
        return true
    }
}

/// Converts mach host ticks (AudioTimeStamp.mHostTime) to seconds on the same clock as
/// CACurrentMediaTime().
enum HostClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func seconds(fromHostTime hostTime: UInt64) -> TimeInterval {
        Double(hostTime) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }
}
