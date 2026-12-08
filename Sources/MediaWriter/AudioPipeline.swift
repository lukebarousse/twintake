// Portions adapted from BetterCapture (https://github.com/jsattler/BetterCapture), Copyright (c) 2026 Joshua Sattler, MIT License.

import AVFoundation
import CoreMedia
import Foundation
import RecorderCore
import Synchronization

/// What one audio track ended up with.
package struct AudioTrackResult: Sendable, Equatable {
    package var role: TrackInfo.Role
    package var trackIndex: Int
    /// Host time of the track's first sample (t0: the head is padded or trimmed to it). Nil when
    /// the track holds no sample. Never the time of a buffer that was cut before t0.
    package var firstPtsHostNs: UInt64?
    /// Host time of the first captured buffer that reached the file, before padding or trimming.
    package var firstCaptureHostNs: UInt64?
    /// Samples in the track, silence included.
    package var frames: Int64
    /// Rate of the track's samples (always 48 kHz now: every buffer is converted to it).
    package var sourceSampleRate: Int
    /// Channels written to the file.
    package var channels: Int
    /// e.g. "1 ch 48 kHz Float32".
    package var sourceFormat: String?
    package var gapPaddedFrames: Int64
    package var overlapTrimmedFrames: Int64
    package var droppedBuffers: Int
    package var failed: Bool
    /// Times the source format changed after the first buffer (each change was converted, not dropped).
    package var formatChanges: Int

    package init(role: TrackInfo.Role, trackIndex: Int, firstPtsHostNs: UInt64?, firstCaptureHostNs: UInt64?,
                 frames: Int64, sourceSampleRate: Int, channels: Int, sourceFormat: String?, gapPaddedFrames: Int64,
                 overlapTrimmedFrames: Int64, droppedBuffers: Int, failed: Bool, formatChanges: Int = 0) {
        self.role = role; self.trackIndex = trackIndex; self.firstPtsHostNs = firstPtsHostNs
        self.firstCaptureHostNs = firstCaptureHostNs; self.frames = frames; self.sourceSampleRate = sourceSampleRate
        self.channels = channels; self.sourceFormat = sourceFormat; self.gapPaddedFrames = gapPaddedFrames
        self.overlapTrimmedFrames = overlapTrimmedFrames; self.droppedBuffers = droppedBuffers; self.failed = failed
        self.formatChanges = formatChanges
    }

    /// Duration of the track in seconds.
    package var durationS: Double? { sourceSampleRate > 0 ? Double(frames) / Double(sourceSampleRate) : nil }

    /// track_stop data for this track: silence inserted for gaps, samples cut for overlaps, buffers dropped.
    package var trackStopData: [String: String] {
        let rate = max(1, sourceSampleRate)
        var data = [
            "gap_silence_ms": GridMath.ms(GridMath.ns(ofAudioFrames: gapPaddedFrames, sampleRate: rate)),
            "overlap_trim_ms": GridMath.ms(GridMath.ns(ofAudioFrames: overlapTrimmedFrames, sampleRate: rate)),
            "dropped_buffers": String(droppedBuffers),
        ]
        if formatChanges > 0 { data["format_changes"] = String(formatChanges) }
        return data
    }
}

/// What reached the file of one audio track so far, for the warning the app shows during a take.
package struct AudioWriteHealth: Sendable, Equatable {
    /// Host time the track was due to start (the scheduled start), once attached to a file.
    package var fileStartNs: UInt64?
    /// Host time just past the newest sample written that was not exactly zero.
    package var lastSoundNs: UInt64?
    /// Buffers that never reached the file (they could not be converted).
    package var lostBuffers = 0
    /// The writer refused a buffer: nothing more reaches this track.
    package var appendFailed = false

    package init(fileStartNs: UInt64? = nil, lastSoundNs: UInt64? = nil, lostBuffers: Int = 0, appendFailed: Bool = false) {
        self.fileStartNs = fileStartNs; self.lastSoundNs = lastSoundNs
        self.lostBuffers = lostBuffers; self.appendFailed = appendFailed
    }

    /// No sample other than exact zero for this long = the track is silent. A live mic always has
    /// a noise floor: a good 24-minute camera mic track had no zero run longer than 0.1 ms.
    package static let silentAfterNs: UInt64 = 3_000_000_000
    /// Lost buffers (about 10 ms each) before the app warns.
    package static let lostBuffersLimit = 10

    /// The problem to show for this track while recording, or nil. The text stays the same while
    /// the problem lasts, so the app beeps and logs once. `fileName` e.g. "camera.mov".
    /// - Parameter watchSilence: false for tracks that are silent by nature (system audio).
    package func problem(fileName: String, nowNs: UInt64, watchSilence: Bool = true) -> String? {
        if appendFailed { return "mic audio stopped: \(fileName) refused it" }
        if lostBuffers >= Self.lostBuffersLimit { return "mic audio is being lost: \(fileName) is missing audio" }
        guard watchSilence, let start = fileStartNs, nowNs > start else { return nil }
        let last = max(lastSoundNs ?? start, start)
        guard nowNs > last, nowNs - last > Self.silentAfterNs else { return nil }
        return "mic silent: no sound reaches \(fileName) (check the mic and its cable)"
    }
}

/// The path for one audio track (a mic, system audio, the camera audio): samples in, aligned PCM out.
///
/// Confined to `queue`, like the video pipelines. Before Start it keeps the last half second of
/// samples, so the head of the track is real audio rather than silence. Until the video fixes
/// t0 it holds samples back, then trims (before t0) or pads (gaps, with silence) them onto the grid.
package final class AudioPipeline: @unchecked Sendable {
    /// Audio kept while prepared, so the track can start exactly at t0.
    package static let prerollNs: Int64 = 500_000_000
    /// Audio held while waiting for the first video frame.
    package static let holdNs: Int64 = 5_000_000_000
    /// Gaps longer than this are logged as warnings.
    package static let reportedGapNs: Int64 = 50_000_000
    /// At most one gap warning this often (it counts the gaps since the last one). The log
    /// flushes each line, so a run of glitches must not write a line per buffer.
    package static let gapReportIntervalNs: Int64 = 2_000_000_000
    package static let finishTimeout: DispatchTimeInterval = .seconds(10)

    package let queue: DispatchQueue
    package let role: TrackInfo.Role
    /// The file this track belongs to, for events.jsonl.
    package let fileName: String
    /// Measures every buffer that arrives (levels, clips, the camera mic detector), before and
    /// during the file. Confined to `queue` like the pipeline.
    package let meter: AudioLevelMeter?

    private let formatLock = NSLock()
    private var firstFormat: CMAudioFormatDescription?

    private var mapper: HostTimeMapper?
    /// The clock `mapper` was built for.
    private var clock: CMClock?
    private var clockChangeLogged = false
    /// Sample time of the last gap warning, and the reported gaps since it.
    private var lastGapWarningPtsNs: UInt64?
    private var unreportedGaps = 0
    private var held: [(buffer: CMSampleBuffer, ptsNs: UInt64)] = []
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var timing: SessionTiming?
    private var events: EventLog?
    private var trackIndex = 0
    private var outputChannels = 1
    private var format: CMAudioFormatDescription?
    private var sampleRate = WriterSettings.audioSampleRate
    /// Host time just past the newest sample seen, for a Stop that waits for the tail.
    private let latestEnd = Mutex<UInt64>(0)
    private var aligner: AudioAligner?
    private var fifo: [CMSampleBuffer] = []
    private var finishing = false
    private var inputFinished = false
    private var appendFailed = false
    private var retryScheduled = false
    private var firstCaptureNs: UInt64?
    /// Converts every buffer to the track format (`format`), set with the aligner.
    private var converter: PCMConverter?
    /// Source format of the last buffer written, to log changes.
    private var lastSourceFormat: CMAudioFormatDescription?
    /// Source format of the first buffer written.
    private var firstSourceFormat: CMAudioFormatDescription?
    private var formatChanges = 0
    private var lostBuffers = 0
    private let health = Mutex(AudioWriteHealth())
    private var finishContinuation: CheckedContinuation<AudioTrackResult, Never>?

    package init(queue: DispatchQueue, role: TrackInfo.Role, fileName: String, meter: AudioLevelMeter? = nil) {
        self.queue = queue
        self.role = role
        self.fileName = fileName
        self.meter = meter
    }

    /// Format of the first buffer seen, once one arrived. Thread-safe.
    package var observedFormat: CMAudioFormatDescription? { formatLock.withLock { firstFormat } }

    /// True once a buffer has arrived, before or during a file. Thread-safe.
    package var hasSeenAudio: Bool { observedFormat != nil }

    /// Host time just past the newest sample that arrived, or 0 before any. Thread-safe.
    package var latestSampleEndNs: UInt64 { latestEnd.withLock { $0 } }

    /// What reached the file so far. Thread-safe.
    package var writeHealth: AudioWriteHealth { health.withLock { $0 } }

    // MARK: Called on `queue` by the capture output

    /// - Parameter clock: the clock the buffer is stamped on (the stream's or the capture
    ///   session's `synchronizationClock`). When it changes (the camera session's clock can change
    ///   when its audio input joins), later buffers are mapped with the new one, like the video.
    package func handle(_ sampleBuffer: CMSampleBuffer, clock: CMClock?) {
        if mapper == nil || !HostTimeMapper.sameClock(clock, self.clock) {
            if mapper != nil, aligner != nil, !clockChangeLogged {
                clockChangeLogged = true
                events?.append(.warning, [
                    "track": role.rawValue, "file": fileName,
                    "message": "The audio clock changed during recording; later audio is mapped with the new clock.",
                ])
            }
            self.clock = clock
            mapper = HostTimeMapper(clock: clock)
        }
        guard let ptsNs = mapper?.hostNs(CMSampleBufferGetPresentationTimeStamp(sampleBuffer)) else { return }
        receive(sampleBuffer, ptsNs: ptsNs)
    }

    /// Takes one PCM buffer whose first sample is stamped `ptsNs` (host clock). On `queue`.
    package func receive(_ sampleBuffer: CMSampleBuffer, ptsNs: UInt64) {
        guard let bufferFormat = CMSampleBufferGetFormatDescription(sampleBuffer),
              CMFormatDescriptionGetMediaType(bufferFormat) == kCMMediaType_Audio,
              CMSampleBufferGetNumSamples(sampleBuffer) > 0
        else { return }
        meter?.process(sampleBuffer, ptsNs: ptsNs)
        formatLock.withLock { if firstFormat == nil { firstFormat = bufferFormat } }
        if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(bufferFormat)?.pointee, asbd.mSampleRate > 0 {
            let end = ptsNs + UInt64(Double(CMSampleBufferGetNumSamples(sampleBuffer)) / asbd.mSampleRate * 1e9)
            latestEnd.withLock { $0 = max($0, end) }
        }
        guard !finishing else { return }

        if aligner == nil {
            if writer != nil, let origin = timing?.originNs {
                setUpAligner(originNs: origin, currentFormat: bufferFormat)
            } else {
                hold(sampleBuffer, ptsNs: ptsNs, limitNs: writer == nil ? Self.prerollNs : Self.holdNs)
                return
            }
        }
        process(sampleBuffer, ptsNs: ptsNs)
        drain()
    }

    // MARK: Lifecycle (any thread)

    package func attach(writer: AVAssetWriter, input: AVAssetWriterInput, trackIndex: Int, channels: Int,
                        timing: SessionTiming, events: EventLog) async {
        let box = WriterInputBox(writer: writer, input: input)
        await queue.run { [self] in
            self.writer = box.writer
            self.input = box.input
            self.trackIndex = trackIndex
            outputChannels = channels
            self.timing = timing
            self.events = events
            health.withLock { $0 = AudioWriteHealth(fileStartNs: timing.startNs) }
        }
    }

    /// Pads the track to the video end, writes everything queued and marks the input finished.
    /// Call after the stream stopped and its queue drained.
    package func finish() async -> AudioTrackResult {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                finishing = true
                finishContinuation = continuation
                guard input != nil, let timing else {
                    markFinished()
                    return
                }
                if aligner == nil { setUpAligner(originNs: timing.audioOriginNs, currentFormat: nil) }
                if let end = timing.audioEndFrame(sampleRate: sampleRate) { aligner?.endFrame = end }
                if let tail = aligner?.planTail() { enqueueSilence(frames: tail.padFrames, at: tail.position) }
                drain()
                queue.asyncAfter(deadline: .now() + Self.finishTimeout) { [weak self] in
                    guard let self, !self.inputFinished else { return }
                    self.appendFailed = true
                    self.markFinished()
                }
            }
        }
    }

    package func releaseBuffers() async {
        await queue.run { [self] in
            held.removeAll()
            fifo.removeAll()
        }
    }

    // MARK: Private, on `queue`

    private func hold(_ buffer: CMSampleBuffer, ptsNs: UInt64, limitNs: Int64) {
        held.append((buffer, ptsNs))
        while let first = held.first, GridMath.delta(ptsNs, first.ptsNs) > limitNs { held.removeFirst() }
    }

    /// Fixes the track format and t0, then replays the held samples onto the grid.
    ///
    /// The track format is fixed: Float32 at 48 kHz with the file's channel count. Every buffer is
    /// converted to it, so a source that changes format (the Cam Link did 0.2 s into a take after
    /// a cold open) keeps recording. Before, the oldest held buffer fixed the format and every later
    /// buffer in another format was dropped: a whole take's camera mic track came out silent.
    private func setUpAligner(originNs: UInt64, currentFormat: CMAudioFormatDescription?) {
        sampleRate = WriterSettings.audioSampleRate
        converter = PCMConverter(sampleRate: Double(sampleRate), channels: outputChannels)
        format = converter?.output.formatDescription
            ?? PCMSampleBuffers.fallbackFormat(sampleRate: Double(sampleRate), channels: outputChannels)
        aligner = AudioAligner(originNs: originNs, sampleRate: sampleRate)
        let replay = held
        held.removeAll()
        for item in replay { process(item.buffer, ptsNs: item.ptsNs) }
    }

    private func process(_ source: CMSampleBuffer, ptsNs: UInt64) {
        guard format != nil, let sourceFormat = CMSampleBufferGetFormatDescription(source) else { return }
        noteSourceFormat(sourceFormat)
        // An AVAssetWriterInput cannot change source format mid-track: convert to the track format.
        guard let buffer = converter?.convert(source) else {
            // The aligner fills the hole with silence at the next buffer; the app warns.
            lostBuffers += 1
            health.withLock { $0.lostBuffers = lostBuffers }
            if lostBuffers == 1 {
                events?.append(.error, [
                    "track": role.rawValue, "file": fileName,
                    "message": "Audio could not be converted to the track format; that audio is missing from this track.",
                    "format": WriterSettings.audioFormatDetail(sourceFormat),
                ])
            }
            return
        }
        if let timing, let end = timing.audioEndFrame(sampleRate: sampleRate) { aligner?.endFrame = end }
        let count = Int64(CMSampleBufferGetNumSamples(buffer))
        let isHead = !(aligner?.started ?? false)
        guard let plan = aligner?.plan(ptsNs: ptsNs, frameCount: count) else { return }

        if firstCaptureNs == nil {
            firstCaptureNs = ptsNs
            logTrackStart(plan: plan, captureNs: ptsNs)
        }
        if plan.padFrames > 0 {
            enqueueSilence(frames: plan.padFrames, at: plan.position)
            let gapNs = GridMath.ns(ofAudioFrames: plan.padFrames, sampleRate: sampleRate)
            if !isHead && gapNs > Self.reportedGapNs { reportGap(gapNs: gapNs, ptsNs: ptsNs) }
        }
        if plan.keepFrames > 0 {
            let start = plan.position + plan.padFrames
            let at = time(ofPosition: start)
            let out = plan.trimFrames == 0 && plan.keepFrames == count
                ? PCMSampleBuffers.retimed(buffer, at: at)
                : PCMSampleBuffers.copy(buffer, frameOffset: Int(plan.trimFrames), frameCount: Int(plan.keepFrames), at: at)
            if let out {
                fifo.append(out)
                if PCMSampleBuffers.hasNonZeroSample(out) {
                    let endNs = ptsNs + UInt64(GridMath.ns(ofAudioFrames: count, sampleRate: sampleRate))
                    health.withLock { $0.lastSoundNs = max($0.lastSoundNs ?? 0, endNs) }
                }
            } else {
                // Keep the timeline intact even if the samples could not be copied.
                enqueueSilence(frames: plan.keepFrames, at: start)
            }
        }
    }

    /// Logs the first few source format changes. Each is converted, so no audio is lost.
    private func noteSourceFormat(_ sourceFormat: CMAudioFormatDescription) {
        defer { lastSourceFormat = sourceFormat }
        guard let last = lastSourceFormat else {
            firstSourceFormat = sourceFormat
            return
        }
        guard !Self.sameStreamFormat(last, sourceFormat) else { return }
        formatChanges += 1
        guard formatChanges <= 5 else { return }
        events?.append(.warning, [
            "track": role.rawValue, "file": fileName,
            "message": "The audio format changed during recording; TwinTake converts it, so the track keeps recording.",
            "from": WriterSettings.audioFormatDetail(last),
            "to": WriterSettings.audioFormatDetail(sourceFormat),
            "changes": String(formatChanges),
        ])
    }

    /// Logs a gap at most every `gapReportIntervalNs`, with the number of gaps since the last line.
    private func reportGap(gapNs: Int64, ptsNs: UInt64) {
        unreportedGaps += 1
        if let last = lastGapWarningPtsNs, GridMath.delta(ptsNs, last) < Self.gapReportIntervalNs { return }
        events?.append(.warning, [
            "track": role.rawValue,
            "message": "Audio gap filled with silence.",
            "gap_ms": GridMath.ms(gapNs),
            "gaps": String(unreportedGaps),
        ])
        lastGapWarningPtsNs = ptsNs
        unreportedGaps = 0
    }

    private func logTrackStart(plan: AudioAligner.Plan, captureNs: UInt64) {
        guard let aligner else { return }
        let firstPts = aligner.originNs + UInt64(GridMath.ns(ofAudioFrames: plan.position, sampleRate: sampleRate))
        var data: [String: String] = [
            "file": fileName,
            "role": role.rawValue,
            "track_index": String(trackIndex),
            "first_pts_host_ns": String(firstPts),
            "first_pts_source": "sample",
            "first_capture_host_ns": String(captureNs),
            "clock": mapper?.label ?? "unknown",
            "arrival_lag_ms": GridMath.ms(GridMath.delta(HostClock.nowNs(), captureNs)),
        ]
        if plan.padFrames > 0 {
            data["head_silence_ms"] = GridMath.ms(GridMath.ns(ofAudioFrames: plan.padFrames, sampleRate: sampleRate))
        }
        if plan.trimFrames > 0 {
            data["head_trim_ms"] = GridMath.ms(GridMath.ns(ofAudioFrames: plan.trimFrames, sampleRate: sampleRate))
        }
        if let source = firstSourceFormat ?? lastSourceFormat {
            data["source_format"] = WriterSettings.audioFormatLabel(source)
            data["source_format_detail"] = WriterSettings.audioFormatDetail(source)
        }
        events?.append(.trackStart, data)
    }

    /// Queues silence in chunks of at most one second.
    private func enqueueSilence(frames: Int64, at position: Int64) {
        guard let format else { return }
        var done: Int64 = 0
        while done < frames {
            let chunk = min(frames - done, Int64(sampleRate))
            if let silence = PCMSampleBuffers.silence(format: format, frameCount: Int(chunk),
                                                      at: time(ofPosition: position + done)) {
                fifo.append(silence)
            }
            done += chunk
        }
    }

    private func time(ofPosition position: Int64) -> CMTime {
        CMTime(value: position, timescale: CMTimeScale(sampleRate))
    }

    private func drain() {
        guard let input, !inputFinished else { return }
        if let writer, writer.status != .writing {
            appendFailed = writer.status == .failed
            fifo.removeAll()
            if finishing { markFinished() }
            return
        }
        while input.isReadyForMoreMediaData, !fifo.isEmpty {
            if !input.append(fifo.removeFirst()) {
                appendFailed = true
                health.withLock { $0.appendFailed = true }
                break
            }
        }
        // While recording, the next buffer (every ~10 ms) drains again; while finishing, retry.
        guard finishing else { return }
        if appendFailed || fifo.isEmpty {
            markFinished()
        } else if !retryScheduled {
            retryScheduled = true
            queue.asyncAfter(deadline: .now() + .milliseconds(5)) { [weak self] in
                self?.retryScheduled = false
                self?.drain()
            }
        }
    }

    private func markFinished() {
        guard !inputFinished else { return }
        inputFinished = true
        if let input, writer?.status == .writing { input.markAsFinished() }
        fifo.removeAll()
        held.removeAll()
        let frames = aligner?.position ?? 0
        let result = AudioTrackResult(
            role: role,
            trackIndex: trackIndex,
            firstPtsHostNs: frames > 0 ? aligner?.originNs : nil,
            firstCaptureHostNs: firstCaptureNs,
            frames: frames,
            sourceSampleRate: sampleRate,
            channels: outputChannels,
            sourceFormat: (firstSourceFormat ?? lastSourceFormat).map(WriterSettings.audioFormatLabel),
            gapPaddedFrames: aligner?.gapPaddedFrames ?? 0,
            overlapTrimmedFrames: aligner?.overlapTrimmedFrames ?? 0,
            droppedBuffers: (aligner?.droppedBuffers ?? 0) + lostBuffers,
            failed: appendFailed,
            formatChanges: formatChanges)
        finishContinuation?.resume(returning: result)
        finishContinuation = nil
    }

    /// Same sample rate, channel count and sample layout.
    package static func sameStreamFormat(_ a: CMAudioFormatDescription, _ b: CMAudioFormatDescription) -> Bool {
        guard let x = CMAudioFormatDescriptionGetStreamBasicDescription(a)?.pointee,
              let y = CMAudioFormatDescriptionGetStreamBasicDescription(b)?.pointee
        else { return false }
        return x.mSampleRate == y.mSampleRate && x.mChannelsPerFrame == y.mChannelsPerFrame
            && x.mFormatID == y.mFormatID && x.mFormatFlags == y.mFormatFlags
            && x.mBitsPerChannel == y.mBitsPerChannel && x.mBytesPerFrame == y.mBytesPerFrame
    }
}
