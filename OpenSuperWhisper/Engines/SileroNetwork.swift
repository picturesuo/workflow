import Accelerate
import Foundation

/// Silero VAD v5.1.2 at 16 kHz, run on the CPU from the bundled
/// `ggml-silero-v5.1.2.bin`.
///
/// WorkFlow ran this file through whisper.cpp until it dropped the Whisper
/// engine. The stop tail's limits and every speaking measurement in History
/// rest on those answers, so the network and the segment rules below follow
/// whisper.cpp f049fff step by step, including its rounding of each
/// convolution's input to half precision. The products are added in single
/// precision, as the WorkFlow that GitHub builds did; whisper.cpp built on an
/// M-series Mac itself adds them in half precision, and its answers differ
/// by up to 0.02.
struct SileroNetwork: Sendable {
    /// Samples judged at once (32 ms).
    static let windowSamples = 512

    /// A matrix product with a bias. A convolution is one too, once the
    /// samples under each kernel position are laid out as a row.
    private struct Layer: Sendable {
        let inputs: Int
        let outputs: Int
        /// `inputs` rows of `outputs`: the file's layout transposed, so a row
        /// of input times this is a row of output.
        let weights: [Float]
        let bias: [Float]

        init(weights: [Float], bias: [Float]) {
            outputs = bias.count
            inputs = weights.count / bias.count
            var transposed = [Float](repeating: 0, count: weights.count)
            vDSP_mtrans(weights, 1, &transposed, 1, vDSP_Length(inputs), vDSP_Length(outputs))
            self.weights = transposed
            self.bias = bias
        }

        func callAsFunction(_ input: [Float]) -> [Float] {
            let rows = input.count / inputs
            var output = [Float](repeating: 0, count: rows * outputs)
            vDSP_mmul(input, 1, weights, 1, &output, 1, vDSP_Length(rows), vDSP_Length(outputs), vDSP_Length(inputs))
            output.withUnsafeMutableBufferPointer { output in
                guard let base = output.baseAddress else { return }
                for row in 0..<rows {
                    vDSP_vadd(base + row * outputs, 1, bias, 1, base + row * outputs, 1, vDSP_Length(outputs))
                }
            }
            return output
        }
    }

    private static let frequencies = 129
    private static let transformSamples = 256
    private static let hop = 128
    private static let hidden = 128
    private static let kernel = 3
    private static let encoderChannels = [frequencies, 128, 64, 64, 128]
    private static let encoderStrides = [1, 2, 2, 1]

    private let transform: Layer
    private let encoder: [Layer]
    private let inputGates: Layer
    private let hiddenGates: Layer
    private let decoder: Layer

    /// Nil when the file is missing, damaged or another model.
    init?(path: String) {
        guard let file = FileManager.default.contents(atPath: path), var reader = GGMLFileReader(file),
              let tensors = reader.tensors() else { return nil }
        func layer(_ weight: String, _ bias: String?, inputs: Int, outputs: Int) -> Layer? {
            guard let weights = tensors[weight], weights.count == inputs * outputs else { return nil }
            guard let bias else { return Layer(weights: weights, bias: [Float](repeating: 0, count: outputs)) }
            guard let bias = tensors[bias], bias.count == outputs else { return nil }
            return Layer(weights: weights, bias: bias)
        }
        let channels = Self.encoderChannels
        let encoder = (0..<4).compactMap { index in
            layer("_model.encoder.\(index).reparam_conv.weight", "_model.encoder.\(index).reparam_conv.bias",
                  inputs: channels[index] * Self.kernel, outputs: channels[index + 1])
        }
        guard encoder.count == 4,
              let transform = layer("_model.stft.forward_basis_buffer", nil,
                                    inputs: Self.transformSamples, outputs: Self.frequencies * 2),
              let inputGates = layer("_model.decoder.rnn.weight_ih", "_model.decoder.rnn.bias_ih",
                                     inputs: Self.hidden, outputs: Self.hidden * 4),
              let hiddenGates = layer("_model.decoder.rnn.weight_hh", "_model.decoder.rnn.bias_hh",
                                      inputs: Self.hidden, outputs: Self.hidden * 4),
              let decoder = layer("_model.decoder.decoder.2.weight", "_model.decoder.decoder.2.bias",
                                  inputs: Self.hidden, outputs: 1)
        else { return nil }
        self.transform = transform
        self.encoder = encoder
        self.inputGates = inputGates
        self.hiddenGates = hiddenGates
        self.decoder = decoder
    }

    /// The speech probability of each window of `samples` (16 kHz mono),
    /// in order, each knowing the windows before it. A last window shorter
    /// than the others is filled with silence.
    func probabilities(_ samples: [Float]) -> [Float] {
        var hidden = [Float](repeating: 0, count: Self.hidden)
        var cell = hidden
        return stride(from: 0, to: samples.count, by: Self.windowSamples).map { start in
            var window = Array(samples[start..<min(start + Self.windowSamples, samples.count)])
            window += [Float](repeating: 0, count: Self.windowSamples - window.count)
            return probability(window, hidden: &hidden, cell: &cell)
        }
    }

    private func probability(_ window: [Float], hidden: inout [Float], cell: inout [Float]) -> Float {
        let pad = Self.hop / 2
        let padded = window[1...pad].reversed() + window + window[(window.count - 1 - pad)..<(window.count - 1)].reversed()
        var frames = [Float]()
        for start in stride(from: 0, through: padded.count - Self.transformSamples, by: Self.hop) {
            frames += padded[start..<(start + Self.transformSamples)]
        }
        let spectrum = transform(Self.halfPrecision(frames))
        let steps = spectrum.count / transform.outputs
        var features = [Float](repeating: 0, count: steps * Self.frequencies)
        for step in 0..<steps {
            for frequency in 0..<Self.frequencies {
                let real = spectrum[step * transform.outputs + frequency]
                let imaginary = spectrum[step * transform.outputs + Self.frequencies + frequency]
                features[step * Self.frequencies + frequency] = sqrtf(real * real + imaginary * imaginary)
            }
        }
        for (index, layer) in encoder.enumerated() {
            let rows = Self.kernelRows(features, channels: Self.encoderChannels[index], stride: Self.encoderStrides[index])
            features = vDSP.threshold(layer(Self.halfPrecision(rows)), to: 0, with: .clampToThreshold)
        }

        let gates = vDSP.add(inputGates(features), hiddenGates(hidden))
        let size = Self.hidden
        for index in 0..<size {
            let kept = Self.sigmoid(gates[size + index]) * cell[index]
            cell[index] = kept + Self.sigmoid(gates[index]) * tanhf(gates[2 * size + index])
            hidden[index] = Self.sigmoid(gates[3 * size + index]) * tanhf(cell[index])
        }
        let voiced = vDSP.threshold(hidden, to: 0, with: .clampToThreshold)
        return Self.sigmoid(decoder(Self.halfPrecision(voiced))[0])
    }

    /// One row per kernel position over `features` (a row of `channels` per
    /// step, silence on both sides): each channel's steps under the kernel.
    private static func kernelRows(_ features: [Float], channels: Int, stride: Int) -> [Float] {
        let steps = features.count / channels
        var rows = [Float]()
        rows.reserveCapacity(steps * channels * kernel)
        for center in Swift.stride(from: 0, to: steps, by: stride) {
            for channel in 0..<channels {
                for step in (center - 1)...(center + 1) {
                    rows.append((0..<steps).contains(step) ? features[step * channels + channel] : 0)
                }
            }
        }
        return rows
    }

    private static func halfPrecision(_ values: [Float]) -> [Float] {
        values.map { Float(Float16($0)) }
    }

    private static func sigmoid(_ value: Float) -> Float {
        1 / (1 + expf(-value))
    }

    // MARK: - Speech stretches

    /// A window at or above this starts speech.
    static let startThreshold: Float = 0.5
    /// A window below this may end it.
    static let endThreshold: Float = 0.35
    private static let minimumSpeechSamples = 4_000
    private static let minimumSilenceSamples = 1_600
    private static let mergedGapSamples = 3_200
    private static let paddingSamples = 480

    /// The stretches of speech in a recording's window probabilities, as
    /// samples from its start: speech over 250 ms, ended by 100 ms of
    /// silence, joined across gaps under 200 ms and padded by 30 ms.
    static func speechRanges(_ probabilities: [Float]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start: Int?
        var silence: Int?

        func close(at end: Int) {
            guard let opened = start, end - opened > minimumSpeechSamples else { return }
            if let last = ranges.last, opened - last.upperBound < mergedGapSamples {
                ranges[ranges.count - 1] = last.lowerBound..<end
            } else {
                ranges.append(opened..<end)
            }
        }

        for (index, probability) in probabilities.enumerated() {
            let sample = index * windowSamples
            if probability >= startThreshold {
                silence = nil
                if start == nil { start = sample }
            } else if probability < endThreshold, start != nil {
                let since = silence ?? sample
                silence = since
                if sample - since >= minimumSilenceSamples {
                    close(at: since)
                    start = nil
                    silence = nil
                }
            }
        }
        let end = probabilities.count * windowSamples
        close(at: end)
        return ranges.map { max($0.lowerBound - paddingSamples, 0)..<min($0.upperBound + paddingSamples, end) }
    }
}

/// Reads the tensors of a whisper.cpp voice-detector model file.
private struct GGMLFileReader {
    private static let magic: Int32 = 0x6767_6d6c
    private static let halfPrecisionType: Int32 = 1

    private let data: Data
    private var offset = 0

    /// Nil unless `data` starts as a 16 kHz Silero model of the shape
    /// `SileroNetwork` runs.
    init?(_ data: Data) {
        self.data = data
        guard integer() == Self.magic, let length = integer(), string(length) == "silero-16k" else { return nil }
        // Version (3), window and context (2), layer count and four layers of
        // three (13), LSTM and output sizes (4). `SileroNetwork` checks every
        // tensor's size, so these are only stepped over.
        guard numbers(22, as: Int32.self) != nil else { return nil }
    }

    mutating func tensors() -> [String: [Float]]? {
        var tensors: [String: [Float]] = [:]
        while offset < data.count {
            // The last layer's one bias has no dimensions.
            guard let dimensions = integer(), (0...4).contains(dimensions), let nameLength = integer(), let type = integer() else { return nil }
            var count = 1
            for _ in 0..<dimensions {
                guard let size = integer(), size > 0 else { return nil }
                let (product, overflow) = count.multipliedReportingOverflow(by: Int(size))
                guard !overflow, product <= data.count else { return nil }
                count = product
            }
            guard let name = string(nameLength),
                  let values = type == Self.halfPrecisionType ? numbers(count, as: Float16.self)?.map(Float.init) : numbers(count, as: Float.self)
            else { return nil }
            tensors[name] = values
        }
        return tensors
    }

    private mutating func integer() -> Int32? {
        numbers(1, as: Int32.self)?.first
    }

    private mutating func string(_ length: Int32) -> String? {
        guard length >= 0, let bytes = numbers(Int(length), as: UInt8.self) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The next `count` values, copied because the file does not align them.
    private mutating func numbers<Value: BitwiseCopyable>(_ count: Int, as type: Value.Type) -> [Value]? {
        let length = count * MemoryLayout<Value>.stride
        guard length <= data.count - offset else { return nil }
        let range = offset..<(offset + length)
        offset += length
        return [Value](unsafeUninitializedCapacity: count) { buffer, filled in
            data.copyBytes(to: buffer, from: range)
            filled = count
        }
    }
}
