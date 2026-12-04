import Foundation
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers

@testable import AudioWaveform

/// Renders the capsule style in awkward sizes, to check that it fits whatever space it's given.
///
/// Set `CAPSULE_RENDER_DIR` to a folder to also write a contact sheet of every case there, to look at.
@MainActor
@Suite("Capsule rendering", .timeLimit(.minutes(1)))
struct CapsuleRenderTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let width: CGFloat
        let height: CGFloat
        let bandCount: Int

        var testDescription: String { "\(name): \(Int(width))×\(Int(height)) pt, \(bandCount) bands" }
    }

    nonisolated static let cases = [
        Case(name: "Typical", width: 240, height: 96, bandCount: 25),
        Case(name: "Narrow", width: 40, height: 96, bandCount: 25),
        Case(name: "Short", width: 240, height: 8, bandCount: 25),
        Case(name: "Wide and short", width: 600, height: 24, bandCount: 25),
        Case(name: "Many bands", width: 240, height: 96, bandCount: 200),
        Case(name: "More bands than points", width: 60, height: 40, bandCount: 200),
        Case(name: "Tiny", width: 12, height: 12, bandCount: 25),
        Case(name: "One band", width: 240, height: 96, bandCount: 1),
    ]

    private static let margin: CGFloat = 16
    private static let scale: CGFloat = 2

    @Test("Capsules stay inside the space they're given", arguments: cases)
    func staysInside(_ testCase: Case) async throws {
        let monitor = await Self.monitorShowingSound(bandCount: testCase.bandCount)
        let renderer = ImageRenderer(
            content: AudioWaveformView(monitor: monitor, chartType: .capsule)
                .frame(width: testCase.width, height: testCase.height)
                .padding(Self.margin)
        )
        renderer.scale = Self.scale
        let image = try #require(renderer.cgImage)
        let alpha = try #require(Self.alpha(of: image))

        // The margin is the same on every side, so it doesn't matter which way up the pixels are.
        // A pixel of slack allows for antialiasing on the edges.
        let frame = CGRect(x: Self.margin, y: Self.margin, width: testCase.width, height: testCase.height)
            .applying(CGAffineTransform(scaleX: Self.scale, y: Self.scale))
            .insetBy(dx: -1, dy: -1)
        var inside = 0
        var outside = 0
        for y in 0..<image.height {
            for x in 0..<image.width where alpha[y * image.width + x] > 0 {
                if frame.contains(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)) {
                    inside += 1
                } else {
                    outside += 1
                }
            }
        }
        #expect(outside == 0, "\(outside) pixels drawn outside the frame")
        #expect(inside > 0, "Nothing drawn")
    }

    @Test("Capsules are slim, never wider than they are tall, and stay in their frame", arguments: cases)
    func capsuleShape(_ testCase: Case) {
        let rect = CGRect(x: 0, y: 0, width: testCase.width, height: testCase.height)
        let levels = (0..<testCase.bandCount).map { Float($0 % 11) * 10 }
        let bars = CapsuleWaveform.bars(levels: levels, in: rect)
        #expect(bars.count == testCase.bandCount)
        for bar in bars {
            #expect(bar.height >= bar.width)
            #expect(bar.width <= rect.height / 2)
            #expect(rect.insetBy(dx: -0.001, dy: -0.001).contains(bar))
        }
    }

    @Test(
        "Write a contact sheet of every case",
        .enabled(if: ProcessInfo.processInfo.environment["CAPSULE_RENDER_DIR"] != nil)
    )
    func contactSheet() async throws {
        let directory = URL(filePath: try #require(ProcessInfo.processInfo.environment["CAPSULE_RENDER_DIR"]))
        var monitors: [AudioWaveformMonitor] = []
        for testCase in Self.cases {
            monitors.append(await Self.monitorShowingSound(bandCount: testCase.bandCount))
        }

        let sheet = VStack(alignment: .leading, spacing: 20) {
            ForEach(Array(zip(Self.cases, monitors)), id: \.0.name) { testCase, monitor in
                VStack(alignment: .leading, spacing: 6) {
                    Text(testCase.testDescription)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.black)
                    AudioWaveformView(monitor: monitor, chartType: .capsule)
                        .frame(width: testCase.width, height: testCase.height)
                        .border(Color.red.opacity(0.6), width: 0.5)
                }
            }
        }
        .padding(24)
        .background(.white)

        let renderer = ImageRenderer(content: sheet)
        renderer.scale = Self.scale
        let image = try #require(renderer.cgImage)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "capsule-contact-sheet.png")
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
    }

    /// A monitor that has shown a mix of tones at different volumes, so the capsules have different heights.
    private static func monitorShowingSound(bandCount: Int) async -> AudioWaveformMonitor {
        let monitor = AudioWaveformMonitor(bandCount: bandCount)
        let sampleRate: Float = 44_100
        let tones: [(frequency: Float, amplitude: Float)] = (0..<40).map { index in
            let position = Float(index)
            let frequency: Float = 60 * pow(Float(16_000) / 60, position / 39)
            let amplitude: Float = 0.05 * (1.1 + sin(position * 0.7))
            return (frequency, amplitude)
        }
        var samples = [Float](repeating: 0, count: 4096)
        for tone in tones {
            let step: Float = 2 * .pi * tone.frequency / sampleRate
            for index in samples.indices {
                samples[index] += tone.amplitude * sin(step * Float(index))
            }
        }
        let silence = monitor.levels
        monitor.process(samples: samples, sampleRate: Double(sampleRate))
        while monitor.levels == silence { await Task.yield() }
        return monitor
    }

    /// The alpha of each pixel, row by row.
    private static func alpha(of image: CGImage) -> [UInt8]? {
        var alpha = [UInt8](repeating: 0, count: image.width * image.height)
        let drawn = alpha.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        return drawn ? alpha : nil
    }
}
