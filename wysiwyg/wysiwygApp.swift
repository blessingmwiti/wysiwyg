import SwiftUI

/// Single menu-bar icon -> one dashboard popup.
/// Universal binary (arm64 + x86_64) via ARCHS_STANDARD; LSUIElement hides the Dock icon.
@main
struct wysiwygApp: App {
    @StateObject private var monitor: SystemMonitor

    init() {
        let m = SystemMonitor()
        _monitor = StateObject(wrappedValue: m)
        m.start() // live label immediately; heavy readers wait for the popup
    }

    var body: some Scene {
        MenuBarExtra {
            ContentView(monitor: monitor)
        } label: {
            MenuBarLabel(status: monitor.menu)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Observes only the tiny quantized menu-bar model, so dashboard updates do
/// not invalidate the status item. Values only change when the rendered text
/// changes, which keeps the menu bar completely idle at a steady state.
private struct MenuBarLabel: View {
    @ObservedObject var status: MenuBarStatus

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "gauge")
            Text(label)
                .monospacedDigit()
        }
    }

    /// Compact live readout: CPU% + net rates. One icon, not seven.
    private var label: String {
        let cpu = Formatters.percent(status.values.cpu)
        // Rates only when something is moving; keeps the bar quiet at idle.
        if status.values.down < 1_000 && status.values.up < 1_000 {
            return cpu
        }
        return "\(cpu) ↓\(compact(status.values.down)) ↑\(compact(status.values.up))"
    }

    private func compact(_ bytesPerSec: Double) -> String {
        switch bytesPerSec {
        case 1_000_000...: return String(format: "%.1fM", bytesPerSec / 1_000_000)
        case 1_000...: return String(format: "%.0fK", bytesPerSec / 1_000)
        default: return String(format: "%.0f", bytesPerSec)
        }
    }
}