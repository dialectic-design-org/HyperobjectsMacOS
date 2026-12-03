//
//  AudioRecordingTap.swift
//  HyperobjectsMacOS
//
//  Copies audio input samples out of the real-time audio callback for recording. Single
//  producer (the AVAudioSinkNode callback) and single consumer (the recorder's writer queue),
//  using a preallocated ring of chunks: the audio thread never allocates or locks.
//

import Foundation
import AVFoundation
import Synchronization

final class AudioRecordingTap: @unchecked Sendable {
    /// One callback's worth of audio.
    struct Chunk {
        /// Planar samples, `channels` planes of `frameCount` floats (copied, owned by the caller).
        let samples: [[Float]]
        let frameCount: Int
        /// Host time (seconds, CACurrentMediaTime clock) of the first sample.
        let hostTime: TimeInterval
    }

    static let slotCount = 256
    static let maxFramesPerSlot = 4096
    /// Recordings keep at most stereo: the first two input channels.
    static let maxChannels = 2

    private let armed = Synchronization.Atomic<Bool>(false)
    private let writeCount = Synchronization.Atomic<Int>(0)
    private let readCount = Synchronization.Atomic<Int>(0)
    private let overflowCount = Synchronization.Atomic<Int>(0)

    /// [slot][channel] -> maxFramesPerSlot floats.
    private let storage: UnsafeMutablePointer<Float>
    private let slotFrames: UnsafeMutablePointer<Int>
    private let slotHostTimes: UnsafeMutablePointer<TimeInterval>

    /// Set from the audio setup (main thread) before arming.
    private(set) var sampleRate: Double = 44_100
    private(set) var channels: Int = 1

    init() {
        let floats = Self.slotCount * Self.maxChannels * Self.maxFramesPerSlot
        storage = .allocate(capacity: floats)
        storage.initialize(repeating: 0, count: floats)
        slotFrames = .allocate(capacity: Self.slotCount)
        slotFrames.initialize(repeating: 0, count: Self.slotCount)
        slotHostTimes = .allocate(capacity: Self.slotCount)
        slotHostTimes.initialize(repeating: 0, count: Self.slotCount)
    }

    deinit {
        storage.deallocate()
        slotFrames.deallocate()
        slotHostTimes.deallocate()
    }

    func configure(sampleRate: Double, inputChannels: Int) {
        self.sampleRate = sampleRate
        self.channels = max(1, min(inputChannels, Self.maxChannels))
    }

    var isArmed: Bool { armed.load(ordering: .acquiring) }

    /// Start collecting; drops anything left over from a previous recording.
    func arm() {
        readCount.store(writeCount.load(ordering: .acquiring), ordering: .releasing)
        overflowCount.store(0, ordering: .relaxed)
        armed.store(true, ordering: .releasing)
    }

    func disarm() {
        armed.store(false, ordering: .releasing)
    }

    /// Chunks dropped because the consumer fell behind.
    var overflows: Int { overflowCount.load(ordering: .relaxed) }

    /// Audio thread. `bufferList` holds non-interleaved Float32 planes (AVAudioEngine's
    /// standard format).
    func write(bufferList: UnsafePointer<AudioBufferList>, frameCount: Int, timestamp: UnsafePointer<AudioTimeStamp>) {
        guard armed.load(ordering: .acquiring), frameCount > 0 else { return }
        let write = writeCount.load(ordering: .relaxed)
        let read = readCount.load(ordering: .acquiring)
        guard write - read < Self.slotCount else {
            overflowCount.add(1, ordering: .relaxed)
            return
        }

        let slot = write % Self.slotCount
        let frames = min(frameCount, Self.maxFramesPerSlot)
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
        for channel in 0..<channels {
            let destination = storage + (slot * Self.maxChannels + channel) * Self.maxFramesPerSlot
            // Mono input feeding a stereo-configured tap (or fewer buffers than expected):
            // repeat the last available plane.
            let bufferIndex = min(channel, abl.count - 1)
            guard bufferIndex >= 0, let data = abl[bufferIndex].mData?.assumingMemoryBound(to: Float.self) else {
                destination.update(repeating: 0, count: frames)
                continue
            }
            destination.update(from: data, count: frames)
        }

        let ts = timestamp.pointee
        let hostTime = ts.mFlags.contains(.hostTimeValid)
            ? HostClock.seconds(fromHostTime: ts.mHostTime)
            : HostClock.seconds(fromHostTime: mach_absolute_time())
        slotFrames[slot] = frames
        slotHostTimes[slot] = hostTime
        writeCount.store(write + 1, ordering: .releasing)
    }

    /// Consumer. Returns (and releases) all chunks written since the last call.
    func drain() -> [Chunk] {
        let write = writeCount.load(ordering: .acquiring)
        var read = readCount.load(ordering: .relaxed)
        var chunks: [Chunk] = []
        while read < write {
            let slot = read % Self.slotCount
            let frames = slotFrames[slot]
            var planes: [[Float]] = []
            for channel in 0..<channels {
                let source = storage + (slot * Self.maxChannels + channel) * Self.maxFramesPerSlot
                planes.append(Array(UnsafeBufferPointer(start: source, count: frames)))
            }
            chunks.append(Chunk(samples: planes, frameCount: frames, hostTime: slotHostTimes[slot]))
            read += 1
        }
        readCount.store(read, ordering: .releasing)
        return chunks
    }
}
