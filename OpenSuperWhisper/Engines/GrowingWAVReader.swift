import AVFoundation
import DictationCore
import Foundation

/// Reads the 16-bit mono 16 kHz PCM samples of a WAV file while the recorder
/// is still writing it.
///
/// The recorder fills in the header's sizes only when it stops, so they are
/// never trusted: the reader takes the format from the `fmt ` chunk, finds
/// where the `data` chunk's samples begin, and returns only whole samples that
/// are already on disk. Each sample is `Int16 / 32768`, the value
/// `AVAudioFile` gives for the same file once it is finished.
///
/// Only `trailingMix` takes a file with several channels; everything else
/// refuses one.
final class GrowingWAVReader {
    enum ReadError: Error, Equatable {
        /// The file is not 16-bit mono 16 kHz PCM, so it is left to the
        /// finished-file path.
        case unsupportedFormat
        case malformedHeader
    }

    static let sampleRate = 16_000
    /// The recorder pads its header to 4 KB; real headers stay well inside this.
    static let maximumHeaderBytes = 65_536

    private let url: URL
    private var handle: FileHandle?
    private var dataOffset: UInt64?
    private var pendingByte: UInt8?
    /// Samples returned so far.
    private(set) var samplesRead = 0

    init(url: URL) {
        self.url = url
    }

    deinit {
        try? handle?.close()
    }

    /// The most samples `readAvailable` could return now, from the file's
    /// size alone: it counts the header and every channel.
    func unreadSamplesAtMost() throws -> Int {
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0
        return size / 2 - samplesRead
    }

    /// The samples not read yet of the finished recording at `finished`, or
    /// nil unless it is the very file read so far and holds nothing else. A
    /// recorder only adds to its file, so what was read of it stands.
    func readRest(of finished: URL) throws -> [Float]? {
        guard let handle else { return nil }
        var read = stat(), final = stat()
        guard fstat(handle.fileDescriptor, &read) == 0, stat(finished.path, &final) == 0,
              read.st_dev == final.st_dev, read.st_ino == final.st_ino else { return nil }
        let rest = try readAvailable()
        let length = try AVAudioFile(forReading: finished).length
        return Int(length) == samplesRead ? rest : nil
    }

    /// Returns the samples written since the last call; empty while the
    /// header is not on disk yet.
    func readAvailable() throws -> [Float] {
        if dataOffset == nil {
            guard let offset = try Self.locateSamples(in: url) else { return [] }
            dataOffset = offset
            handle = try FileHandle(forReadingFrom: url)
            try handle?.seek(toOffset: offset)
        }
        guard let handle else { return [] }
        let data = try handle.readToEnd() ?? Data()
        guard !data.isEmpty || pendingByte != nil else { return [] }
        var bytes = [UInt8]()
        bytes.reserveCapacity(data.count + 1)
        if let pendingByte { bytes.append(pendingByte) }
        bytes.append(contentsOf: data)
        let whole = bytes.count / 2 * 2
        pendingByte = whole < bytes.count ? bytes[whole] : nil
        let samples = Self.decode(bytes[0..<whole])
        samplesRead += samples.count
        return samples
    }

    /// The last `seconds` of whole samples already on disk, and how many
    /// seconds are on disk in all; nil while the header is not on disk. It
    /// reads only the end, so its cost does not grow with the recording.
    static func trailingSamples(of url: URL, seconds: TimeInterval) throws -> (samples: [Float], totalSeconds: TimeInterval)? {
        guard let end = try trailingFrames(of: url, seconds: seconds, anyChannelCount: false) else { return nil }
        return (end.interleaved, end.totalSeconds)
    }

    /// `trailingSamples` for a file with any number of channels, mixed to
    /// one by the rule the recognizers' audio is mixed by, measured over the
    /// stretch read. A file with one channel is returned as it is.
    static func trailingMix(of url: URL, seconds: TimeInterval) throws -> (samples: [Float], totalSeconds: TimeInterval)? {
        guard let end = try trailingFrames(of: url, seconds: seconds, anyChannelCount: true) else { return nil }
        guard end.channels > 1 else { return (end.interleaved, end.totalSeconds) }
        let frames = end.interleaved.count / end.channels
        var channelEnergy = [Double](repeating: 0, count: end.channels)
        var sumEnergy = 0.0
        for frame in 0..<frames {
            var sum = 0.0
            for channel in 0..<end.channels {
                let sample = Double(end.interleaved[frame * end.channels + channel])
                channelEnergy[channel] += sample * sample
                sum += sample
            }
            sumEnergy += sum * sum
        }
        let heard = ChannelMixCore.plan(.init(channelEnergy: channelEnergy, sumEnergy: sumEnergy, frames: frames)).channels
        let mix = (0..<frames).map { frame in
            heard.reduce(Float(0)) { $0 + end.interleaved[frame * end.channels + $1] } / Float(heard.count)
        }
        return (mix, end.totalSeconds)
    }

    /// The last `seconds` of whole frames on disk, channels interleaved.
    private static func trailingFrames(
        of url: URL, seconds: TimeInterval, anyChannelCount: Bool
    ) throws -> (interleaved: [Float], channels: Int, totalSeconds: TimeInterval)? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: maximumHeaderBytes) ?? Data()
        guard let (offset, channels) = try locateFrames(inHeader: [UInt8](header), anyChannelCount: anyChannelCount) else { return nil }
        let end = try handle.seekToEnd()
        guard end > offset else { return ([], channels, 0) }
        let frameBytes = UInt64(channels) * 2
        let available = (end - offset) / frameBytes * frameBytes
        let wanted = UInt64(max(0, seconds) * Double(sampleRate)) * frameBytes
        let start = offset + available - min(wanted, available)
        try handle.seek(toOffset: start)
        let data = try handle.read(upToCount: Int(offset + available - start)) ?? Data()
        let bytes = [UInt8](data)
        let samples = decode(bytes[0..<(bytes.count / Int(frameBytes) * Int(frameBytes))])
        return (samples, channels, Double(available / frameBytes) / Double(sampleRate))
    }

    private static func decode(_ bytes: ArraySlice<UInt8>) -> [Float] {
        var samples = [Float]()
        samples.reserveCapacity(bytes.count / 2)
        var index = bytes.startIndex
        while index + 1 < bytes.endIndex {
            let value = Int16(bitPattern: UInt16(bytes[index]) | UInt16(bytes[index + 1]) << 8)
            samples.append(Float(value) / 32_768)
            index += 2
        }
        return samples
    }

    /// Where the samples begin, or nil while the header is incomplete.
    static func locateSamples(in url: URL) throws -> UInt64? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: maximumHeaderBytes) ?? Data()
        return try locateSamples(inHeader: [UInt8](header))
    }

    static func locateSamples(inHeader bytes: [UInt8]) throws -> UInt64? {
        try locateFrames(inHeader: bytes, anyChannelCount: false)?.offset
    }

    private static func locateFrames(inHeader bytes: [UInt8], anyChannelCount: Bool) throws -> (offset: UInt64, channels: Int)? {
        func ascii(_ offset: Int) -> String {
            String(bytes: bytes[offset..<offset + 4], encoding: .ascii) ?? ""
        }
        func uint32(_ offset: Int) -> UInt32 {
            (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << (8 * $1) }
        }
        func uint16(_ offset: Int) -> UInt16 {
            UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
        }
        guard bytes.count >= 12 else { return nil }
        guard ascii(0) == "RIFF", ascii(8) == "WAVE" else { throw ReadError.malformedHeader }
        var offset = 12
        var formatChannels: Int?
        while offset + 8 <= bytes.count {
            let id = ascii(offset)
            let size = Int(uint32(offset + 4))
            let body = offset + 8
            if id == "data" {
                guard let formatChannels else { throw ReadError.malformedHeader }
                return (UInt64(body), formatChannels)
            }
            if id == "fmt " {
                guard size >= 16, body + 16 <= bytes.count else { return nil }
                var formatTag = uint16(body)
                let channels = uint16(body + 2)
                let sampleRate = uint32(body + 4)
                let bitsPerSample = uint16(body + 14)
                // WAVE_FORMAT_EXTENSIBLE names its real format in a sub-GUID.
                if formatTag == 0xFFFE {
                    guard size >= 40, body + 26 <= bytes.count else { return nil }
                    formatTag = uint16(body + 24)
                }
                guard formatTag == 1, channels == 1 || (anyChannelCount && channels > 1), sampleRate == UInt32(Self.sampleRate), bitsPerSample == 16 else {
                    throw ReadError.unsupportedFormat
                }
                formatChannels = Int(channels)
            }
            guard size < maximumHeaderBytes else { throw ReadError.malformedHeader }
            offset = body + size + (size % 2)
        }
        if offset >= maximumHeaderBytes { throw ReadError.malformedHeader }
        return nil
    }
}
