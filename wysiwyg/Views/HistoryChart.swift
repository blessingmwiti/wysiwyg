import SwiftUI

/// Minimal sparkline drawn with a single Canvas. Replaces Swift Charts: one
/// draw call instead of ~120 mark views per chart, no layout tree, and the
/// newest sample always sits at the right edge.
struct HistoryChart: View {
    let values: [Double]
    let tint: Color
    /// Normalise network-style spikes with a fixed ceiling; nil = 0...max(1, peak).
    var ceiling: Double? = nil

    var body: some View {
        Canvas { context, size in
            let samples = values.count > 60 ? Array(values.suffix(60)) : values
            guard samples.count > 1, size.width > 1, size.height > 1 else { return }

            let rect = CGRect(origin: .zero, size: size).insetBy(dx: 0.75, dy: 1)
            let top = max(0.0001, ceiling ?? max(1, samples.max() ?? 1))
            let count = samples.count
            let startSlot = 59 - (count - 1)

            func point(_ index: Int) -> CGPoint {
                let x = rect.minX + rect.width * CGFloat(startSlot + index) / 59
                let v = min(1, max(0, samples[index] / top))
                return CGPoint(x: x, y: rect.maxY - rect.height * CGFloat(v))
            }

            var line = Path()
            line.move(to: point(0))
            for i in 1..<count {
                let previous = point(i - 1)
                let current = point(i)
                let mid = CGPoint(x: (previous.x + current.x) / 2,
                                  y: (previous.y + current.y) / 2)
                line.addQuadCurve(to: mid, control: previous)
            }
            line.addLine(to: point(count - 1))

            var fill = line
            fill.addLine(to: CGPoint(x: point(count - 1).x, y: rect.maxY))
            fill.addLine(to: CGPoint(x: point(0).x, y: rect.maxY))
            fill.closeSubpath()

            context.fill(fill, with: .linearGradient(
                Gradient(colors: [tint.opacity(0.22), tint.opacity(0.02)]),
                startPoint: CGPoint(x: rect.minX, y: rect.minY),
                endPoint: CGPoint(x: rect.minX, y: rect.maxY)))
            context.stroke(line, with: .color(tint), lineWidth: 1.5)
        }
        .frame(height: 34)
        .accessibilityHidden(true)
    }
}