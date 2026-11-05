import SwiftUI
import AppKit

/// The single-popup dashboard: everything in one place.
struct ContentView: View {
    @ObservedObject var monitor: SystemMonitor
    @Environment(\.openURL) private var openURL

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                header
                updateBanner
                CPUView(snap: monitor.cpu, history: monitor.cpuHistory,
                        logicalCores: monitor.system.logicalCores)
                MemoryView(snap: monitor.memory, history: monitor.memHistory)
                GPUView(state: monitor.gpu, history: monitor.gpuHistory)
                NetworkView(snap: monitor.network,
                            downHistory: monitor.downHistory,
                            upHistory: monitor.upHistory,
                            publicIP: monitor.publicIP)
                DiskBatteryView(disk: monitor.disk, battery: monitor.battery)
                    .equatable()
                FansView(controller: monitor.fans)
                SensorsProcessesView(sensors: monitor.sensors, processes: monitor.topProcesses)
                    .equatable()
                footer
            }
            .padding(12)
        }
        .scrollIndicators(.hidden)
        .frame(width: 400, height: 640)
        .onAppear { monitor.dashboardDidAppear() }
        .onDisappear { monitor.dashboardDidDisappear() }
        // The popup's own window is the most reliable visibility signal:
        // SwiftUI's onAppear/onDisappear alone vary across macOS releases.
        .background(WindowVisibilityReader { visible in
            monitor.setDashboardVisible(visible)
        })
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("wysiwyg")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                Spacer()
                Text("up \(Formatters.uptime(since: monitor.system.bootDate))")
                    .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
            }
            Text(headerSubtitle)
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.horizontal, 2)
    }

    private var headerSubtitle: String {
        let s = monitor.system
        let cores: String
        if s.hasClusterInfo {
            cores = "\(s.performanceCores)P + \(s.efficiencyCores)E · \(s.physicalCores) physical / \(s.logicalCores) logical"
        } else {
            cores = "\(s.physicalCores) physical / \(s.logicalCores) logical"
        }
        return "\(s.chipName) · \(cores) · macOS \(s.osVersion)"
    }

    private var updateBanner: some View {
        Group {
            if case .available(let v, let urlString) = monitor.update,
               monitor.shouldShowUpdate(v) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(.blue)
                    Text("v\(v) available")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Button("Download") {
                        if let url = URL(string: urlString) { openURL(url) }
                    }
                    .buttonStyle(.link).font(.system(size: 12))
                    Button("Later") { monitor.skipUpdate(v) }
                    .buttonStyle(.link).font(.system(size: 12))
                }
                .padding(8)
                .background(.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(monitor.system.hostname)
                    .font(.system(size: 11)).foregroundStyle(.tertiary)
                    .lineLimit(1)
                Spacer()
                Text("v\(monitor.appVersion)")
                    .font(.system(size: 11)).foregroundStyle(.tertiary)
                    .monospacedDigit()
                Button("Quit") {
                    monitor.prepareForTermination()
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.link)
                .font(.system(size: 11))
            }
            HStack {
                Spacer()
                // Static arrow: the old repeating offset animation ran for as
                // long as the popup stayed open, burning a compositor frame
                // every 60 Hz for a purely decorative nudge.
                Text("👉")
                    .font(.system(size: 11))
                Link("Built by Blessing", destination: URL(string: "https://blessingmwiti.com")!)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.blue)
                    .underline()
                    .onHover { inside in
                        if inside { NSCursor.pointingHand.push() }
                        else { NSCursor.pop() }
                    }
                Text("·")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Link("♥ Support", destination: URL(string: "https://github.com/sponsors/blessingmwiti")!)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.blue)
                    .underline()
                    .onHover { inside in
                        if inside { NSCursor.pointingHand.push() }
                        else { NSCursor.pop() }
                    }
                Spacer()
            }
        }
        .padding(.horizontal, 2)
    }
}

/// Reports whether the menu-bar popup window is actually on screen. Observes
/// the hosted NSWindow (key/occlusion/miniaturize/close) and debounces "gone"
/// so the initial attach race can't hide a popup that is still opening.
private struct WindowVisibilityReader: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> WindowProbeView {
        let view = WindowProbeView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: WindowProbeView, context: Context) {
        nsView.onChange = onChange
    }
}

private final class WindowProbeView: NSView {
    var onChange: ((Bool) -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var lastReported: Bool?
    private var pendingHide: DispatchWorkItem?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeObservers()
        pendingHide?.cancel()
        pendingHide = nil
        guard let window else {
            report(false)
            return
        }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.willCloseNotification
        ]
        for name in names {
            observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                self?.evaluate()
            })
        }
        DispatchQueue.main.async { [weak self] in self?.evaluate() }
    }

    private func evaluate() {
        guard let window else { report(false); return }
        let visible = window.isVisible
            && !window.isMiniaturized
            && window.occlusionState.contains(.visible)
        if visible {
            pendingHide?.cancel()
            pendingHide = nil
            report(true)
        } else if pendingHide == nil {
            // Give the presentation animation a beat before declaring the
            // popup closed; avoids a false "hidden" while it is attaching.
            let item = DispatchWorkItem { [weak self] in
                self?.pendingHide = nil
                self?.report(false)
            }
            pendingHide = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
        }
    }

    private func report(_ visible: Bool) {
        guard visible != lastReported else { return }
        lastReported = visible
        onChange?(visible)
    }

    private func removeObservers() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    deinit {
        pendingHide?.cancel()
        removeObservers()
    }
}