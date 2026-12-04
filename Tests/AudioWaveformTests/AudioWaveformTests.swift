import AVFoundation
import Foundation
import Testing

@testable import AudioWaveform

private func sine(_ frequency: Float, count: Int, sampleRate: Float = 44_100, amplitude: Float = 0.01) -> [Float] {
    (0..<count).map { amplitude * sin(2 * .pi * frequency * Float($0) / sampleRate) }
}

private let silentLevels = [Float](repeating: 0, count: 25)

@Suite("Processor")
struct AudioWaveformProcessorTests {
    private let processor = AudioWaveformProcessor(fftSize: 4096, bandCount: 25, frequencyRange: 60...16_000)

    @Test("A tone shows up in the band for its frequency, at any sample rate", arguments: [Float(100), 1_000, 5_000, 12_000], [44_100.0, 48_000])
    func toneBand(frequency: Float, sampleRate: Double) throws {
        let levels = processor.process(
            samples: sine(frequency, count: 4096, sampleRate: Float(sampleRate), amplitude: 0.1), sampleRate: sampleRate
        )
        #expect(levels.count == 25)
        let peak = try #require(levels.indices.max { levels[$0] < levels[$1] })
        let expected = log(frequency / 60) / log(16_000 / 60) * 25
        #expect(abs(Float(peak) + 0.5 - expected) <= 1.2)
    }

    @Test("Levels are in decibels", arguments: [(Float(1), Float(100)), (0.1, 75), (0.01, 50), (0.00001, 0)])
    func levels(amplitude: Float, expected: Float) throws {
        // Exactly on a bin, so that all of the tone is in it.
        let samples = sine(93 * 44_100 / 4096, count: 4096, amplitude: amplitude)
        let peak = try #require(processor.process(samples: samples, sampleRate: 44_100).max())
        #expect(abs(peak - expected) < 1)
    }

    @Test("Any range and size works", arguments: [Float(0)...1, 20...20, 30_000...90_000, 0...100_000], [0, 1, 25, 500])
    func extremeRanges(range: ClosedRange<Float>, count: Int) {
        for fftSize in [16, 4096] {
            let processor = AudioWaveformProcessor(fftSize: fftSize, bandCount: count, frequencyRange: range)
            let levels = processor.process(samples: sine(1_000, count: fftSize), sampleRate: 44_100)
            #expect(levels.count == max(1, count))
            #expect(levels.allSatisfy { (0...100).contains($0) })
        }
    }

    @Test("Sizes vDSP doesn't support are rounded up", arguments: [(-1, 16), (0, 16), (1000, 1024), (1024, 1024), (1500, 2048)])
    func unsupportedSize(requested: Int, actual: Int) {
        #expect(AudioWaveformProcessor(fftSize: requested, bandCount: 8, frequencyRange: 60...16_000).fftSize == actual)
    }

    @Test("Silence, and no input at all, are zero")
    func silence() {
        #expect(processor.process(samples: [Float](repeating: 0, count: 4096), sampleRate: 44_100) == silentLevels)
        #expect(processor.process(samples: [], sampleRate: 44_100) == silentLevels)
        #expect(processor.process(samples: sine(440, count: 4096), sampleRate: 0) == silentLevels)
    }

    @Test("Short input is padded, and leaves nothing behind for the next call")
    func shortInput() {
        let first = processor.process(samples: sine(1_000, count: 1024), sampleRate: 44_100)
        _ = processor.process(samples: sine(3_000, count: 4096), sampleRate: 44_100)
        #expect(processor.process(samples: sine(1_000, count: 1024), sampleRate: 44_100) == first)
        #expect(first.contains { $0 > 0 })
    }

    @Test("A buffer gives the same result as its samples")
    func buffer() throws {
        let samples = sine(440, count: 4096, sampleRate: 48_000)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        buffer.frameLength = 4096
        let channel = try #require(buffer.floatChannelData?.pointee)
        for (index, sample) in samples.enumerated() { channel[index] = sample }
        #expect(processor.process(buffer: buffer) == processor.process(samples: samples, sampleRate: 48_000))
    }
}

@MainActor
@Suite("Monitor", .timeLimit(.minutes(1)))
struct AudioWaveformMonitorTests {
    @Test("Starts silent, shows what it processes, and resets")
    func processing() async {
        let monitor = AudioWaveformMonitor()
        #expect(monitor.levels == silentLevels)

        monitor.process(samples: sine(1_000, count: 4096), sampleRate: 44_100)
        while monitor.levels == silentLevels { await Task.yield() }

        monitor.reset()
        #expect(monitor.levels == silentLevels)
    }

    @Test("Resetting drops levels that are waiting to be shown")
    func resetDropsPending() async {
        let monitor = AudioWaveformMonitor()
        monitor.process(samples: sine(1_000, count: 4096), sampleRate: 44_100)
        monitor.reset()
        for _ in 0..<100 { await Task.yield() }
        #expect(monitor.levels == silentLevels)
    }
}

@Suite("Animatable levels")
struct AnimatableLevelsTests {
    @Test("Interpolates like any other vector, even between different numbers of bands")
    func interpolation() {
        let from = AnimatableLevels(values: [0, 100])
        let to = AnimatableLevels(values: [50, 0, 80])
        var change = to - from
        change.scale(by: 0.5)
        #expect((from + change).values == [25, 50, 40])
        #expect((from + .zero) == from)
        #expect(AnimatableLevels(values: [3, 4]).magnitudeSquared == 25)
    }
}
