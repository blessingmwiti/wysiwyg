import SwiftUI

/// Reusable dashboard card: icon + title header, big value, subtitle, sparkline slot.
struct StatCard<Content: View>: View {
    let icon: String
    let tint: Color
    let title: String
    let value: String
    let subtitle: String?
    @ViewBuilder let content: Content

    init(icon: String, tint: Color, title: String, value: String, subtitle: String? = nil,
         @ViewBuilder content: () -> Content = { EmptyView() }) {
        self.icon = icon; self.tint = tint; self.title = title
        self.value = value; self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .foregroundStyle(tint)
                    .font(.system(size: 12, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Spacer()
                Text(value)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(2)
            }
            content
        }
        .padding(10)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Thin usage bar (CPU cores, memory pressure, disk). Canvas = one draw call,
/// no GeometryReader / ZStack layout overhead per bar.
struct UsageBar: View {
    let fraction: Double
    let tint: Color

    var body: some View {
        Canvas { context, size in
            guard size.width > 0, size.height > 0 else { return }
            let radius = size.height / 2
            let track = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: radius)
            context.fill(track, with: .color(.secondary.opacity(0.18)))

            let width = max(3, size.width * min(1, max(0, fraction)))
            let fillRect = CGRect(x: 0, y: 0, width: min(width, size.width), height: size.height)
            let fill = Path(roundedRect: fillRect, cornerRadius: radius)
            context.fill(fill, with: .color(tint))
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }
}

/// Uniform grid of per-core bars for the E/P cluster blocks and the Intel
/// fallback. Same visual language as the old LazyVGrid, but a single Canvas:
/// no flex layout every tick, no view per core.
struct CoreBarGrid: View {
    let values: [Double]
    let tint: Color
    var columns: Int = 4

    private let barHeight: CGFloat = 6
    private let gap: CGFloat = 4

    private var rowCount: Int {
        guard !values.isEmpty else { return 0 }
        return (values.count + columns - 1) / columns
    }

    var body: some View {
        Canvas { context, size in
            guard !values.isEmpty, size.width > 0 else { return }
            let cellWidth = (size.width - gap * CGFloat(columns - 1)) / CGFloat(columns)
            guard cellWidth > 0 else { return }

            for (index, value) in values.enumerated() {
                let row = index / columns
                let column = index % columns
                let origin = CGPoint(x: CGFloat(column) * (cellWidth + gap),
                                     y: CGFloat(row) * (barHeight + gap))
                let track = Path(roundedRect: CGRect(origin: origin,
                                                     size: CGSize(width: cellWidth, height: barHeight)),
                                 cornerRadius: 3)
                context.fill(track, with: .color(.secondary.opacity(0.18)))

                let fraction = min(1, max(0, value))
                let filled = max(3, cellWidth * fraction)
                let fill = Path(roundedRect: CGRect(origin: origin,
                                                    size: CGSize(width: filled, height: barHeight)),
                                cornerRadius: 3)
                context.fill(fill, with: .color(value > 0.85 ? .red : tint))
            }
        }
        .frame(height: CGFloat(rowCount) * barHeight + CGFloat(max(0, rowCount - 1)) * gap)
        .accessibilityHidden(true)
    }
}