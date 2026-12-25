import AudioToolbox
import AVFoundation
import Foundation

/// Rewrites a History recording kept as uncompressed PCM into AAC in an M4A
/// file, about a fifth of the size.
///
/// AAC ships only while Parakeet v3 makes no more word errors on AAC copies
/// than on the originals. The benchmark that compared them, the
/// `segmented-aac` variant of `LongFormPathComparisonTests`, is last in
/// commit 10b9edd.
enum RecordingAudioCompressor {
    /// Bits a second per channel, by sample rate; an import at any other
    /// sample rate stays WAV. macOS's AAC encoder takes none above 48 kHz.
    /// At 16 kHz and 32 kbps Parakeet v3 made one more word error on the
    /// held-out corpus than on the original WAVs; 48 kbps is the most the
    /// encoder accepts there. At 11.025 and 12 kHz the most is 32 kbps, which
    /// made 2 and 4 more word errors in 14,723 words, so both are left out.
    /// At 8 kHz the most is 24 kbps, which made 3 fewer.
    static let bitRatePerChannel: [Double: UInt32] = [
        8_000: 24_000, 16_000: 48_000, 22_050: 48_000, 24_000: 48_000,
        32_000: 48_000, 44_100: 48_000, 48_000: 48_000,
    ]
    /// AAC above two channels needs a channel layout the recorder never
    /// writes, so recordings with more channels stay uncompressed.
    static let maximumChannels: AVAudioChannelCount = 2
    static let compressedExtension = "m4a"
    /// The suffix of an M4A still being written; a pass deletes leftovers.
    static let partialSuffix = ".compressing.m4a"

    enum Outcome: Equatable {
        case compressed(bytesBefore: Int64, bytesAfter: Int64)
        /// The file is already compressed, over 4 GB, has more channels than
        /// `maximumChannels` or a sample rate `bitRatePerChannel` does not
        /// have, is not audio this Mac can read in full, or its AAC copy
        /// would not be smaller.
        case skipped
    }

    struct VerificationFailed: LocalizedError {
        var errorDescription: String? { "The compressed copy did not match the recording's length." }
    }

    /// Whether `file` holds linear PCM that `compress` would rewrite.
    static func isCompressible(_ file: AVAudioFile) -> Bool {
        let format = file.fileFormat
        return format.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM
            && format.channelCount <= maximumChannels
            && bitRatePerChannel[format.sampleRate] != nil
            && file.length > 0
    }

    /// Writes an AAC copy of `source` to `destination`, then reads it back
    /// and checks it holds as many sample frames as the source. On any
    /// failure the partial copy is removed and `source` is untouched; the
    /// caller removes `source` only after it has recorded the new file.
    /// `encode` writes the copy; tests pass one that writes a copy cut short.
    static func compress(
        _ source: URL, to destination: URL,
        encode: (AVAudioFile, URL) throws -> Void = RecordingAudioCompressor.encode
    ) throws -> Outcome {
        // A WAV with 32-bit sizes reads no further than 4 GB, so a copy of a
        // longer one would match what was read and still lose its end with
        // the original.
        guard fileSize(source) <= UInt32.max, let input = try? AVAudioFile(forReading: source), isCompressible(input)
        else { return .skipped }
        let partial = destination.deletingLastPathComponent()
            .appendingPathComponent(destination.deletingPathExtension().lastPathComponent + partialSuffix)
        try? FileManager.default.removeItem(at: partial)
        do {
            try encode(input, partial)
            guard decodesCompletely(partial, frames: input.length) else { throw VerificationFailed() }
            // The container's fixed cost outweighs the audio in a very short
            // file; keeping the WAV then saves more and loses nothing.
            guard fileSize(partial) < fileSize(source) else {
                try? FileManager.default.removeItem(at: partial)
                return .skipped
            }
            // Recorded on the file itself before it takes its final name, so
            // any copy at that name without it was not made here.
            try markCopy(partial, of: source)
            // Fails rather than replace a file already at `destination`,
            // which may be another recording's audio.
            try FileManager.default.moveItem(at: partial, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
        return .compressed(bytesBefore: fileSize(source), bytesAfter: fileSize(destination))
    }

    /// Whether `url` decodes from start to end as audio of `frames` sample
    /// frames. AAC frames come in packets of 1024; the file's priming and
    /// remainder are trimmed on reading, so lengths match exactly when the
    /// encoder kept every sample.
    static func decodesCompletely(_ url: URL, frames: AVAudioFramePosition) -> Bool {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0, abs(file.length - frames) <= 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536) else { return false }
        var decoded: AVAudioFramePosition = 0
        while decoded < file.length {
            guard (try? file.read(into: buffer)) != nil, buffer.frameLength > 0 else { return false }
            decoded += AVAudioFramePosition(buffer.frameLength)
        }
        return decoded == file.length
    }

    /// The extended attribute naming the WAV a copy was made from.
    static let provenanceAttribute = "com.picturesuo.WorkFlow.compressedFrom"

    static func markCopy(_ copy: URL, of source: URL) throws {
        let value = Array(source.lastPathComponent.utf8)
        let status = copy.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return setxattr(path, provenanceAttribute, value, value.count, 0, 0)
        }
        guard status == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Whether `copy` is a copy this app made of the file named `sourceName`.
    static func isCopy(_ copy: URL, of sourceName: String) -> Bool {
        var value = [UInt8](repeating: 0, count: 256)
        let length = copy.withUnsafeFileSystemRepresentation { path -> Int in
            guard let path else { return -1 }
            return getxattr(path, provenanceAttribute, &value, value.count, 0, XATTR_NOFOLLOW)
        }
        return length > 0 && String(decoding: value[0..<length], as: UTF8.self) == sourceName
    }

    static func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    }

    /// ExtAudioFile rather than AVAudioFile: only the former lets the file
    /// reserve header room for the known duration. AVAudioFile leaves about
    /// 23 kB of padding in every M4A, more than a short dictation's audio.
    static func encode(_ input: AVAudioFile, to url: URL) throws {
        let processing = input.processingFormat
        guard let bitRatePerChannel = bitRatePerChannel[processing.sampleRate] else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioFormatUnsupportedDataFormatError))
        }
        var aac = AudioStreamBasicDescription(
            mSampleRate: processing.sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: processing.channelCount,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var fileRef: ExtAudioFileRef?
        try check(ExtAudioFileCreateWithURL(
            url as CFURL, kAudioFileM4AType, &aac, nil,
            AudioFileFlags.eraseFile.rawValue | AudioFileFlags.dontPageAlignAudioData.rawValue,
            &fileRef
        ))
        guard let file = fileRef else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioFileUnspecifiedError)) }
        var disposed = false
        defer { if !disposed { ExtAudioFileDispose(file) } }

        var audioFile: AudioFileID?
        var size = UInt32(MemoryLayout<AudioFileID?>.size)
        try check(ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioFile, &size, &audioFile))
        if let audioFile {
            var seconds = Float64(input.length) / processing.sampleRate
            try check(AudioFileSetProperty(audioFile, kAudioFilePropertyReserveDuration, UInt32(MemoryLayout<Float64>.size), &seconds))
        }

        var client = processing.streamDescription.pointee
        try check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client))

        var converter: AudioConverterRef?
        size = UInt32(MemoryLayout<AudioConverterRef?>.size)
        try check(ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioConverter, &size, &converter))
        if let converter {
            var bitRate = bitRatePerChannel * processing.channelCount
            try check(AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &bitRate))
            // The converter re-reads its settings only when told its
            // configuration changed.
            var config: Unmanaged<CFArray>? = nil
            try check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ConverterConfig, UInt32(MemoryLayout<Unmanaged<CFArray>?>.size), &config))
        }

        guard let buffer = AVAudioPCMBuffer(pcmFormat: processing, frameCapacity: 16_384) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudio_MemFullError))
        }
        while input.framePosition < input.length {
            try input.read(into: buffer)
            guard buffer.frameLength > 0 else { break }
            try check(ExtAudioFileWrite(file, buffer.frameLength, buffer.audioBufferList))
        }
        disposed = true
        try check(ExtAudioFileDispose(file))
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}
