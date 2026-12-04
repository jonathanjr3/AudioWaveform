import AVFoundation
import Accelerate
import Observation
import Synchronization

/// Owns a vDSP DFT setup, which must be destroyed manually.
///
/// `@unchecked Sendable` because the setup is never modified after it's created, and vDSP only reads from it.
private final class DFTSetup: @unchecked Sendable {
    let pointer: OpaquePointer

    init?(length: Int) {
        guard let pointer = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(length), .FORWARD) else { return nil }
        self.pointer = pointer
    }

    deinit {
        vDSP_DFT_DestroySetup(pointer)
    }
}

/// Turns audio samples into the levels of frequency bands. Safe to call from any thread.
final class AudioWaveformProcessor: Sendable {
    /// The level of a full-scale tone. Silence is 0.
    static let maximumLevel: Float = 100

    /// Anything quieter is silence, in decibels relative to full scale.
    private static let quietestDecibels: Float = -80

    /// Buffers reused between calls.
    private struct Buffers {
        var realIn: [Float]
        var realOut: [Float]
        var imagOut: [Float]
        var magnitudes: [Float]
        /// The FFT bins in each band, for the sample rate they were worked out for.
        var bands: (sampleRate: Double, bins: [Range<Int>]) = (0, [])
    }

    let fftSize: Int
    let bandCount: Int

    private let frequencyRange: ClosedRange<Float>
    private let setup: DFTSetup
    private let window: [Float]
    /// The imaginary input to the DFT, which is always zero because audio is real.
    private let zeroImaginary: [Float]
    private let buffers: Mutex<Buffers>

    init(fftSize: Int, bandCount: Int, frequencyRange: ClosedRange<Float>) {
        var size = max(16, fftSize)
        var setup = DFTSetup(length: size)
        if setup == nil {
            size = Self.nextPowerOfTwo(size)
            setup = DFTSetup(length: size)
        }
        guard let setup else {
            preconditionFailure("Couldn't create an FFT of \(size) samples")
        }

        self.setup = setup
        self.fftSize = size
        self.bandCount = max(1, bandCount)
        self.frequencyRange = frequencyRange
        // A Hann window, doubled so that a steady tone keeps the height it has without a window.
        self.window = vDSP.multiply(2, vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false))
        let zeros = [Float](repeating: 0, count: size)
        self.zeroImaginary = zeros
        self.buffers = Mutex(Buffers(
            realIn: zeros, realOut: zeros, imagOut: zeros, magnitudes: [Float](repeating: 0, count: size / 2)
        ))
    }

    var silence: [Float] { [Float](repeating: 0, count: bandCount) }

    func process(buffer: AVAudioPCMBuffer) -> [Float] {
        guard let channelData = buffer.floatChannelData?.pointee else { return silence }
        let samples = UnsafeBufferPointer(start: channelData, count: Int(buffer.frameLength))
        return process(samples: samples, sampleRate: buffer.format.sampleRate)
    }

    func process(samples: [Float], sampleRate: Double) -> [Float] {
        samples.withUnsafeBufferPointer { process(samples: $0, sampleRate: sampleRate) }
    }

    private func process(samples: UnsafeBufferPointer<Float>, sampleRate: Double) -> [Float] {
        let count = min(samples.count, fftSize)
        guard count > 0, sampleRate > 0 else { return silence }
        let input = UnsafeBufferPointer(rebasing: samples.prefix(count))

        return buffers.withLock { buffers in
            if count == fftSize {
                vDSP.multiply(input, window, result: &buffers.realIn)
            } else {
                // The window only fits a whole frame. A shorter one is padded with silence instead.
                vDSP.clear(&buffers.realIn)
                buffers.realIn.replaceSubrange(0..<count, with: input)
            }

            vDSP_DFT_Execute(setup.pointer, buffers.realIn, zeroImaginary, &buffers.realOut, &buffers.imagOut)

            // Only the first half: the rest mirrors it.
            let binCount = vDSP_Length(fftSize / 2)
            buffers.realOut.withUnsafeMutableBufferPointer { real in
                buffers.imagOut.withUnsafeMutableBufferPointer { imaginary in
                    var complex = DSPSplitComplex(realp: real.baseAddress!, imagp: imaginary.baseAddress!)
                    vDSP_zvabs(&complex, 1, &buffers.magnitudes, 1, binCount)
                }
            }

            if buffers.bands.sampleRate != sampleRate {
                buffers.bands = (sampleRate, bins(sampleRate: Float(sampleRate)))
            }
            return buffers.bands.bins.map { band in
                // A full-scale tone has a magnitude of half the number of samples.
                let amplitude = vDSP.maximum(buffers.magnitudes[band]) * 2 / Float(count)
                let decibels = 20 * log10(max(amplitude, .leastNormalMagnitude))
                return min(max(1 - decibels / Self.quietestDecibels, 0), 1) * Self.maximumLevel
            }
        }
    }

    /// The bins in each band. Bands are spaced logarithmically, as pitch is heard, and have at least one bin each.
    private func bins(sampleRate: Float) -> [Range<Int>] {
        let binWidth = sampleRate / Float(fftSize)
        let lowest = max(frequencyRange.lowerBound, binWidth)
        let highest = max(min(frequencyRange.upperBound, sampleRate / 2), lowest)

        func bin(_ edge: Int) -> Int {
            Int((lowest * pow(highest / lowest, Float(edge) / Float(bandCount)) / binWidth).rounded())
        }
        return (0..<bandCount).map { band in
            let start = min(max(bin(band), 1), fftSize / 2 - 1)
            let end = min(max(bin(band + 1), start + 1), fftSize / 2)
            return start..<end
        }
    }

    private static func nextPowerOfTwo(_ value: Int) -> Int {
        1 << (Int.bitWidth - (value - 1).leadingZeroBitCount)
    }
}

/// Publishes how loud each band of frequencies is, for ``AudioWaveformView`` to show.
@MainActor
@Observable
public final class AudioWaveformMonitor {
    public static let shared = AudioWaveformMonitor()

    /// The level of each band, from the lowest frequencies to the highest: 0 is silence, and 100 is full scale.
    public private(set) var levels: [Float]

    private let processor: AudioWaveformProcessor

    /// The newest levels that are waiting to be shown. While some are waiting, newer ones replace them
    /// instead of scheduling another update, so a busy main actor doesn't fall behind.
    nonisolated private let pending = Mutex<[Float]?>(nil)

    /// - Parameters:
    ///   - fftSize: The number of samples in each FFT. Sizes that Accelerate doesn't support are rounded up to a power of two.
    ///   - bandCount: The number of bands to show.
    ///   - frequencyRange: The frequencies to show, in hertz.
    public init(fftSize: Int = 4096, bandCount: Int = 25, frequencyRange: ClosedRange<Float> = 60...16_000) {
        let processor = AudioWaveformProcessor(fftSize: fftSize, bandCount: bandCount, frequencyRange: frequencyRange)
        self.processor = processor
        self.levels = processor.silence
    }

    /// Shows silence, dropping any levels that are waiting to be shown.
    ///
    /// Remove your tap first: a buffer that is still being processed can show its levels afterwards.
    public func reset() {
        pending.withLock { $0 = nil }
        levels = processor.silence
    }

    /// Shows the levels of the first channel of a buffer. Call it from any thread, such as an `installTap` block.
    ///
    /// It allocates memory, so don't call it from a real-time render callback.
    nonisolated public func process(buffer: AVAudioPCMBuffer) {
        show(processor.process(buffer: buffer))
    }

    /// Shows the levels of some samples. Call it from any thread.
    ///
    /// It allocates memory, so don't call it from a real-time render callback.
    nonisolated public func process(samples: [Float], sampleRate: Double) {
        show(processor.process(samples: samples, sampleRate: sampleRate))
    }

    nonisolated private func show(_ newLevels: [Float]) {
        let isScheduled = pending.withLock { waiting in
            let isScheduled = waiting != nil
            waiting = newLevels
            return isScheduled
        }
        guard !isScheduled else { return }
        Task { @MainActor [weak self] in
            guard let self, let newest = pending.withLock({ $0.take() }) else { return }
            levels = newest
        }
    }
}
