import SwiftUI
import Charts

public enum WaveformChartType: Sendable {
    case line
    case bar
    case area
    case capsule
}

public struct AudioWaveformView: View {
    private let monitor: AudioWaveformMonitor

    private let style: AnyShapeStyle
    private let chartType: WaveformChartType
    private let interpolationMethod: InterpolationMethod

    public init<S: ShapeStyle>(
        monitor: AudioWaveformMonitor = .shared,
        style: S = Color.blue,
        chartType: WaveformChartType = .line,
        interpolationMethod: InterpolationMethod = .catmullRom
    ) {
        self.monitor = monitor
        self.style = AnyShapeStyle(style)
        self.chartType = chartType
        self.interpolationMethod = interpolationMethod
    }

    public var body: some View {
        // Read here only. Anything that reads them separately, such as a `GeometryReader`, may be updated
        // before this body, and so before the animation below is set.
        let levels = monitor.levels
        Group {
            switch chartType {
            case .capsule:
                CapsuleWaveform(levels: levels)
                    .fill(style)
            default:
                chartWaveform(levels: levels)
            }
        }
        .animation(.easeOut, value: levels)
    }

    private func chartWaveform(levels: [Float]) -> some View {
        // Each index is a fixed band of frequencies, so it is the band's identity.
        Chart(levels.indices, id: \.self) { index in
            let level = levels[index]
            switch chartType {
            case .bar:
                // A category for each band, so that the bars share the width there is.
                BarMark(x: .value("Frequency", String(index)), y: .value("Level", level), width: .ratio(0.7))
                    .foregroundStyle(style)
            case .area:
                AreaMark(x: .value("Frequency", index), y: .value("Level", level))
                    .interpolationMethod(interpolationMethod)
                    .foregroundStyle(style)
            default:
                LineMark(x: .value("Frequency", index), y: .value("Level", level))
                    .interpolationMethod(interpolationMethod)
                    .foregroundStyle(style)
            }
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartYScale(domain: 0...AudioWaveformProcessor.maximumLevel)
    }
}

/// A row of vertically centered capsules, one for each level.
@Animatable
struct CapsuleWaveform: Shape {
    var levels: AnimatableLevels

    init(levels: [Float]) {
        self.levels = AnimatableLevels(values: levels)
    }

    func path(in rect: CGRect) -> Path {
        Path { path in
            for bar in Self.bars(levels: levels.values, in: rect) {
                path.addRoundedRect(in: bar, cornerSize: CGSize(width: bar.width / 2, height: bar.width / 2))
            }
        }
    }

    /// The frame of each capsule. Each is at least as tall as it is wide, so its ends are always round.
    static func bars(levels: [Float], in rect: CGRect) -> [CGRect] {
        let step = rect.width / CGFloat(max(levels.count, 1))
        // No wider than half the height, so loud bands in a short space still read as capsules, not blobs.
        let width = min(max(step * 0.55, rect.width * 0.01), step, rect.height / 2)
        let minHeight = max(width, rect.height * 0.05)

        return levels.enumerated().map { index, level in
            let fraction = CGFloat(level / AudioWaveformProcessor.maximumLevel)
            let height = min(max(minHeight, fraction * rect.height), rect.height)
            return CGRect(
                x: rect.minX + (CGFloat(index) + 0.5) * step - width / 2,
                y: rect.midY - height / 2,
                width: width,
                height: height
            )
        }
    }
}

/// Levels that SwiftUI can animate. Missing values count as 0, so the number of bands may change.
struct AnimatableLevels: VectorArithmetic {
    var values: [Float]

    static let zero = AnimatableLevels(values: [])

    static func + (lhs: Self, rhs: Self) -> Self { combine(lhs, rhs, +) }
    static func - (lhs: Self, rhs: Self) -> Self { combine(lhs, rhs, -) }

    mutating func scale(by factor: Double) {
        for index in values.indices {
            values[index] *= Float(factor)
        }
    }

    var magnitudeSquared: Double {
        values.reduce(0) { $0 + Double($1 * $1) }
    }

    private static func combine(_ lhs: Self, _ rhs: Self, _ operation: (Float, Float) -> Float) -> Self {
        let count = max(lhs.values.count, rhs.values.count)
        return AnimatableLevels(values: (0..<count).map { index in
            operation(
                index < lhs.values.count ? lhs.values[index] : 0,
                index < rhs.values.count ? rhs.values[index] : 0
            )
        })
    }
}
