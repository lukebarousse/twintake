import AVFoundation
import Testing
@testable import MediaWriter
import RecorderCore

/// The 2026-12-07 take: the Cam Link's audio changed format 0.2 s into a take, and the camera mic
/// track came out silent for 23 minutes (every buffer in the new format was dropped).
@Suite struct AudioFormatChangeTests {
    /// Buffers of `frames` samples at `rate` in `format`, every sample `value`.
    private static func buffer(_ format: AVAudioFormat, frames: Int, value: Float) -> CMSampleBuffer {
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        pcm.frameLength = AVAudioFrameCount(frames)
        let channels = Int(format.channelCount)
        if let data = pcm.floatChannelData {
            if format.isInterleaved {
                for i in 0..<(frames * channels) { data[0][i] = value }
            } else {
                for c in 0..<channels { for i in 0..<frames { data[c][i] = value } }
            }
        } else if let data = pcm.int16ChannelData {
            let v = Int16(value * 32767)
            if format.isInterleaved {
                for i in 0..<(frames * channels) { data[0][i] = v }
            } else {
                for c in 0..<channels { for i in 0..<frames { data[c][i] = v } }
            }
        }
        return PCMSampleBuffers.makeSampleBuffer(from: pcm, format: format.formatDescription, at: .zero)!
    }

    /// Peak level per 100 ms block of the file's first audio track.
    private static func blockPeaks(_ url: URL) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(output)
        #expect(reader.startReading())
        var samples: [Float] = []
        var channels = 1
        while let sb = output.copyNextSampleBuffer() {
            if let f = CMSampleBufferGetFormatDescription(sb),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(f)?.pointee {
                channels = Int(asbd.mChannelsPerFrame)
            }
            guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var data = [Float](repeating: 0, count: length / 4)
            _ = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            samples += data
        }
        let block = 4800 * channels
        return stride(from: 0, to: samples.count - block + 1, by: block).map { start in
            samples[start..<start + block].map(abs).max() ?? 0
        }
    }

    private struct Run {
        let result: AudioTrackResult
        let peaks: [Float]
        let warnings: [String]
        let health: AudioWriteHealth
    }

    /// Feeds `before` while prepared (held, as before a take starts), then `during` once the
    /// file runs, 10 ms buffers back to back from 0.3 s before t0. The file is 2 channels.
    private func run(before: [(AVAudioFormat, Float)], during: [(AVAudioFormat, Float)]) async throws -> Run {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audio-fmt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("audio.mov")
        let writer = try WriterSettings.makeWriter(url: url, frameRate: .fps23_976)
        let input = WriterSettings.makeAudioInput(channels: 2)
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let events = try EventLog(url: dir.appendingPathComponent("events.jsonl"))
        let origin = HostClock.nowNs() - 10_000_000_000
        let queue = DispatchQueue(label: "test.audio.fmt")
        let pipeline = AudioPipeline(queue: queue, role: .mic, fileName: "camera.mov")

        func buffers(_ list: [(AVAudioFormat, Float)], from index: Int) -> [(CMSampleBuffer, UInt64)] {
            list.enumerated().map { k, item in
                let frames = Int(item.0.sampleRate / 100)
                let pts = origin - 300_000_000 + UInt64(index + k) * 10_000_000
                return (Self.buffer(item.0, frames: frames, value: item.1), pts)
            }
        }
        let held = SampleBuffersBox(items: buffers(before, from: 0))
        await queue.run { for (b, t) in held.items { pipeline.receive(b, ptsNs: t) } }

        let timing = SessionTiming(frameRate: .fps23_976, startNs: origin)
        await pipeline.attach(writer: writer, input: input, trackIndex: 0, channels: 2, timing: timing, events: events)
        timing.setOrigin(origin)
        let live = SampleBuffersBox(items: buffers(during, from: before.count))
        await queue.run { for (b, t) in live.items { pipeline.receive(b, ptsNs: t) } }
        let health = pipeline.writeHealth
        let result = await pipeline.finish()
        await writer.finishWriting()
        events.close()
        let warnings = try EventLog.read(dir.appendingPathComponent("events.jsonl"))
            .filter { $0.type == .warning || $0.type == .error }.compactMap { $0.data?["message"] }
        return Run(result: result, peaks: try await Self.blockPeaks(url), warnings: warnings, health: health)
    }

    static let int16Interleaved = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: true)!
    static let floatInterleaved = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true)!
    static let floatPlanar = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
    static let mono441 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false)!

    /// The bad take: preroll in one format, then the device switches right after the start.
    /// Every sample after the switch must reach the file.
    @Test func formatChangeAfterStartKeepsRecording() async throws {
        let before = Array(repeating: (Self.int16Interleaved, Float(0.25)), count: 30)
        let during = Array(repeating: (Self.int16Interleaved, Float(0.25)), count: 20)
            + Array(repeating: (Self.floatInterleaved, Float(0.5)), count: 200)
        let run = try await run(before: before, during: during)

        #expect(run.result.droppedBuffers == 0)
        #expect(run.result.formatChanges == 1)
        #expect(run.result.sourceFormat == "2 ch 48 kHz Int16")
        // 0.3 s before t0 is trimmed: 2.2 s of audio from t0 on.
        #expect(run.result.frames == 2 * 48_000 + 9_600)
        #expect(run.peaks.count == 22)
        // First 0.2 s at 0.25, then 0.5 to the end: never silent.
        #expect(run.peaks.prefix(2).allSatisfy { abs($0 - 0.25) < 0.01 })
        #expect(run.peaks.dropFirst(2).allSatisfy { abs($0 - 0.5) < 0.01 })
        #expect(run.warnings.contains { $0.contains("TwinTake converts it") })
        #expect(!run.warnings.contains { $0.contains("missing") })
        #expect(run.health.lostBuffers == 0 && !run.health.appendFailed)
    }

    /// A track that is already in the track format is written as is; interleaved Float32 (the
    /// Cam Link's usual format) converts without a format-change warning.
    @Test func steadyFormatHasNoWarnings() async throws {
        for format in [Self.floatPlanar, Self.floatInterleaved] {
            let run = try await run(before: Array(repeating: (format, Float(0.3)), count: 10),
                                    during: Array(repeating: (format, Float(0.3)), count: 130))
            #expect(run.result.droppedBuffers == 0 && run.result.formatChanges == 0)
            #expect(run.warnings.isEmpty)
            #expect(run.peaks.count == 11 && run.peaks.allSatisfy { abs($0 - 0.3) < 0.01 })
        }
    }

    /// Another rate and channel count mid-take still lands at 48 kHz on the same timeline.
    @Test func rateAndChannelChangeConverts() async throws {
        let during = Array(repeating: (Self.floatPlanar, Float(0.4)), count: 50)
            + Array(repeating: (Self.mono441, Float(0.4)), count: 100)
        let run = try await run(before: [], during: during)
        #expect(run.result.formatChanges == 1)
        #expect(run.result.sourceSampleRate == 48_000)
        // 1.2 s from t0 (0.3 s of the buffers fall before it), within the aligner's 10 ms tolerance.
        #expect(abs(run.result.frames - 57_600) <= 480)
        // Resampling rings a little at the switch; the level holds.
        #expect(run.peaks.count >= 11)
        #expect(run.peaks.allSatisfy { $0 > 0.3 })
    }

    @Test func nonZeroSampleCheck() {
        #expect(!PCMSampleBuffers.hasNonZeroSample(Self.buffer(Self.floatPlanar, frames: 480, value: 0)))
        #expect(PCMSampleBuffers.hasNonZeroSample(Self.buffer(Self.floatPlanar, frames: 480, value: 0.001)))
        #expect(PCMSampleBuffers.hasNonZeroSample(Self.buffer(Self.int16Interleaved, frames: 480, value: 0.01)))
    }
}

/// The warning the app shows while recording when a mic track is not being recorded.
@Suite struct AudioWriteHealthTests {
    let s: UInt64 = 1_000_000_000
    let start: UInt64 = 1_000_000_000_000

    @Test func silentTrackWarnsAfterThreeSeconds() {
        let fresh = AudioWriteHealth(fileStartNs: start)
        #expect(fresh.problem(fileName: "camera.mov", nowNs: start + 2 * s) == nil)
        #expect(fresh.problem(fileName: "camera.mov", nowNs: start + 4 * s)?.hasPrefix("mic silent") == true)
        let sound = AudioWriteHealth(fileStartNs: start, lastSoundNs: start + 10 * s)
        #expect(sound.problem(fileName: "camera.mov", nowNs: start + 12 * s) == nil)
        #expect(sound.problem(fileName: "camera.mov", nowNs: start + 14 * s)?.contains("camera.mov") == true)
        // The text stays the same while it lasts: the app beeps once.
        #expect(sound.problem(fileName: "camera.mov", nowNs: start + 14 * s)
                    == sound.problem(fileName: "camera.mov", nowNs: start + 60 * s))
        #expect(sound.problem(fileName: "screen.mov", nowNs: start + 60 * s, watchSilence: false) == nil)
        #expect(AudioWriteHealth().problem(fileName: "camera.mov", nowNs: start) == nil)
    }

    @Test func lostAudioAndFailedWriterWarn() {
        #expect(AudioWriteHealth(fileStartNs: start, lastSoundNs: start, lostBuffers: 9)
                    .problem(fileName: "camera.mov", nowNs: start + s) == nil)
        #expect(AudioWriteHealth(fileStartNs: start, lastSoundNs: start, lostBuffers: 10)
                    .problem(fileName: "camera.mov", nowNs: start + s)?.hasPrefix("mic audio is being lost") == true)
        #expect(AudioWriteHealth(fileStartNs: start, lastSoundNs: start, appendFailed: true)
                    .problem(fileName: "camera.mov", nowNs: start + s)?.hasPrefix("mic audio stopped") == true)
    }
}

private struct SampleBuffersBox: @unchecked Sendable { let items: [(CMSampleBuffer, UInt64)] }
