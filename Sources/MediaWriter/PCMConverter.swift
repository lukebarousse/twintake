import AVFoundation
import CoreMedia

/// Converts captured PCM buffers to one fixed track format, so a source format change (a capture
/// card can switch format right after it opens) never reaches the writer input.
///
/// An AVAssetWriterInput keeps the source format of its first buffer; before this, every buffer
/// in another format was dropped and a 23-minute camera mic track came out silent (2026-12-07).
/// Not thread-safe: confine it to one queue, like `AudioPipeline`.
package final class PCMConverter {
    /// The format of every buffer `convert` returns.
    package let output: AVAudioFormat
    private var converter: AVAudioConverter?
    private var converterSource: CMAudioFormatDescription?

    package init(output: AVAudioFormat) {
        self.output = output
    }

    /// Float32, non-interleaved, `sampleRate`, `channels` channels.
    package convenience init?(sampleRate: Double, channels: Int) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate,
                                         channels: AVAudioChannelCount(max(1, channels)))
        else { return nil }
        self.init(output: format)
    }

    /// `buffer` in `output` format, stamped zero (the pipeline retimes it). The same buffer when it
    /// is already in that format. Nil when it cannot be converted.
    package func convert(_ buffer: CMSampleBuffer) -> CMSampleBuffer? {
        guard let source = CMSampleBufferGetFormatDescription(buffer) else { return nil }
        if AudioPipeline.sameStreamFormat(source, output.formatDescription) { return buffer }
        let frames = CMSampleBufferGetNumSamples(buffer)
        guard frames > 0 else { return nil }
        if converterSource == nil || !AudioPipeline.sameStreamFormat(source, converterSource!) {
            converter = Self.makeConverter(from: source, to: output)
            converterSource = source
        }
        guard let converter else { return nil }

        let inFormat = converter.inputFormat
        guard let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
        input.frameLength = AVAudioFrameCount(frames)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
            buffer, at: 0, frameCount: Int32(frames), into: input.mutableAudioBufferList) == noErr
        else { return nil }

        let ratio = output.sampleRate / inFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(frames) * ratio).rounded(.up)) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return nil }
        if inFormat.sampleRate == output.sampleRate {
            do { try converter.convert(to: out, from: input) } catch { return nil }
        } else {
            var fed = false
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, inputStatus in
                if fed {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                fed = true
                inputStatus.pointee = .haveData
                return input
            }
            guard status != .error, error == nil else { return nil }
        }
        guard out.frameLength > 0 else { return nil }
        return PCMSampleBuffers.makeSampleBuffer(from: out, format: output.formatDescription, at: .zero)
    }

    private static func makeConverter(from source: CMAudioFormatDescription, to output: AVAudioFormat) -> AVAudioConverter? {
        let input = AVAudioFormat(cmAudioFormatDescription: source)
        guard input.sampleRate > 0, input.channelCount > 0,
              let converter = AVAudioConverter(from: input, to: output)
        else { return nil }
        // No priming: the pipeline places every buffer by its own timestamp.
        converter.primeMethod = .none
        // More channels than the track (rare): mix them down rather than drop the extra ones.
        if input.channelCount > output.channelCount { converter.downmix = true }
        return converter
    }
}

extension PCMSampleBuffers {
    /// True when any sample of `buffer` is not exactly zero. A live mic never sends long runs of
    /// exact zeros (its noise floor), so a track of only zeros is not being recorded.
    package static func hasNonZeroSample(_ buffer: CMSampleBuffer) -> Bool {
        var blockBuffer: CMBlockBuffer?
        var sizeNeeded = 0
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            buffer, bufferListSizeNeededOut: &sizeNeeded, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil) == noErr,
            sizeNeeded > 0
        else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: sizeNeeded, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            buffer, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: sizeNeeded,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &blockBuffer) == noErr
        else { return false }
        for audio in UnsafeMutableAudioBufferListPointer(list) {
            guard let data = audio.mData else { continue }
            let bytes = UnsafeRawBufferPointer(start: data, count: Int(audio.mDataByteSize))
            // Float -0.0 counts as sound here; harmless for a silence check.
            if bytes.contains(where: { $0 != 0 }) { return true }
        }
        return false
    }
}
