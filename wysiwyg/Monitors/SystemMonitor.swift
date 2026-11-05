import Foundation
import Combine
import AppKit

/// Menu-bar label state in its own observable object. Publishing a dashboard
/// update no longer invalidates the status-item label, and values are
/// quantized to exactly what the label shows, so at idle it isn't redrawn.
final class MenuBarStatus: ObservableObject {
    struct Values: Equatable {
        var cpu: Double = 0
        var down: Double = 0
        var up: Double = 0
    }

    @Published private(set) var values = Values()

    func update(cpu: Double, down: Double, up: Double) {
        let next = Values(cpu: (min(1, max(0, cpu)) * 100).rounded() / 100,
                          down: Self.quantizedRate(down), up: Self.quantizedRate(up))
        if next != values { values = next }
    }

    /// Round to the precision the compact menu label actually displays: 0
    /// below 1 KB/s, whole KB/s below 1 MB/s, 0.1 MB/s above.
    private static func quantizedRate(_ rate: Double) -> Double {
        guard rate >= 1_000, rate.isFinite else { return 0 }
        if rate < 1_000_000 { return (rate / 1_000).rounded() * 1_000 }
        return (rate / 100_000).rounded() * 100_000
    }
}

/// Polls readers on an adaptive cadence and publishes snapshots + history.
/// Single source of truth for the dashboard (one menu-bar popup).
///
/// Energy model:
/// - The menu-bar label only needs aggregate CPU + network rates: those run
///   at 1 Hz with timer tolerance. Memory isn't shown in the label, so it
///   isn't read while the popup is closed.
/// - While closed, dashboard state and history aren't published at all, so
///   SwiftUI/Combine are completely quiet. A slow fallback cadence still
///   refreshes everything in case window-visibility detection ever misses.
/// - Heavy work (per-core CPU, GPU, disks, battery, SMC sensors/fans,
///   process enumeration) runs only while the popup is visible.
/// - Nothing heavy runs at launch; opening the popup triggers one immediate
///   complete refresh, so the data is current on first paint.
/// - Sampling pauses entirely while the display/system sleeps or the session
///   is inactive.
@MainActor
final class SystemMonitor: ObservableObject {
    @Published private(set) var cpu = CPUReader.Snapshot(average: 0, perCore: [], user: 0, system: 0, eAverage: 0, pAverage: 0, eCount: 0, pCount: 0)
    @Published private(set) var memory = MemoryReader.Snapshot(total: 1, used: 0, free: 1, cachedFiles: 0, appMemory: 0, wired: 0, compressed: 0, swapTotal: 0, swapUsed: 0, kernelPressure: nil)
    @Published private(set) var gpu: GPUReader.State = .unavailable(reason: "Starting…")
    @Published private(set) var network = NetworkReader.Snapshot(downRate: 0, upRate: 0, totalDown: 0, totalUp: 0, interfaces: [], primaryLocalIP: nil)
    @Published private(set) var disk = DiskReader.Snapshot(volumes: [], readRate: nil, writeRate: nil)
    @Published private(set) var battery = BatteryReader.Snapshot(isPresent: false, level: 1, isCharging: false, isCharged: false, timeRemainingMinutes: nil, cycleCount: nil, health: nil, healthSource: .none, fullChargeMah: nil, designMah: nil, condition: nil, temperatureC: nil, powerSource: "AC")
    @Published private(set) var sensors = SensorReader.Snapshot(readings: [])
    @Published private(set) var topProcesses: [ProcessReader.Proc] = []
    @Published private(set) var publicIP: String?
    @Published private(set) var update: UpdateChecker.Result = .unknown
    let system = SystemInfo.current()
    /// Per-fan Auto/Manual helper (SMC). Refreshed on the slow sensor cadence.
    let fans = FanController()
    /// Observed directly by the status-item label.
    let menu = MenuBarStatus()

    var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    // Rolling history for sparklines (last ~60 samples).
    @Published private(set) var cpuHistory: [Double] = []
    @Published private(set) var memHistory: [Double] = []
    @Published private(set) var downHistory: [Double] = []
    @Published private(set) var upHistory: [Double] = []
    @Published private(set) var gpuHistory: [Double] = []

    private let cpuReader = CPUReader()
    private let memReader = MemoryReader()
    private let gpuReader = GPUReader()
    private let netReader = NetworkReader()
    private let diskReader = DiskReader()
    private let batteryReader = BatteryReader()
    private let sensorReader = SensorReader()
    private let procReader = ProcessReader()
    private let updateChecker = UpdateChecker()
    private let skippedUpdateKey = "wysiwyg.skippedUpdate"

    private var timer: Timer?
    private var tick = 0
    private var started = false
    private var pauseReasons = Set<String>()
    private var observers: [NSObjectProtocol] = []
    private var ipTask: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?
    private var ipFetchInFlight = false
    private var lastIPAttempt: Date?
    private var lastIPSuccess: Date?
    private var lastUpdateCheck: Date?
    private(set) var isDashboardVisible = false
    /// 1 Hz only while someone is looking at the dashboard; 5 s while the
    /// popup is closed. The menu-bar label is still live enough to glance at,
    /// and the expensive AppKit status-item redraw happens 5× less often.
    private var timerInterval: TimeInterval { isDashboardVisible ? 1.0 : 5.0 }

    func start() {
        guard !started else { return }
        started = true
        observePowerEvents()
        refreshMenuData()   // live label immediately; no heavy readers
        startTimer()
        // Give launch a moment to settle before touching the network.
        lastUpdateCheck = Date()
        updateTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.performUpdateCheck()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        ipTask?.cancel()
        updateTask?.cancel()
        let center = NSWorkspace.shared.notificationCenter
        observers.forEach { center.removeObserver($0) }
        observers.removeAll()
    }

    // MARK: - Dashboard visibility (drives the adaptive cadence)

    /// Idempotent; called from SwiftUI appear/disappear and NSWindow events.
    func setDashboardVisible(_ visible: Bool) {
        guard isDashboardVisible != visible else { return }
        isDashboardVisible = visible
        restartTimer()
        if visible {
            Task { @MainActor [weak self] in
                guard let self, self.isDashboardVisible else { return }
                self.refreshAll()
                self.refreshPublicIPIfNeeded()
                // Rates from the hidden cadence span a long gap. One quick
                // follow-up turns them into recent (sub-second) numbers.
                try? await Task.sleep(nanoseconds: 800_000_000)
                guard self.isDashboardVisible, self.pauseReasons.isEmpty else { return }
                self.refreshQuick()
            }
        } else {
            ipTask?.cancel()
            netReader.persist(force: true)
        }
    }

    func dashboardDidAppear() { setDashboardVisible(true) }
    func dashboardDidDisappear() { setDashboardVisible(false) }

    // MARK: - Sampling

    /// One cheap tick: only what the menu bar needs. Used at launch and after
    /// wake, before the timer starts.
    private func refreshMenuData() {
        let cpuSnap = cpuReader.sample(includePerCore: true)
        let netSnap = netReader.sample()
        menu.update(cpu: cpuSnap.average, down: netSnap.downRate, up: netSnap.upRate)
    }

    /// Complete on-demand refresh when the popup opens (or after wake).
    private func refreshAll() {
        tick &+= 1
        sampleCPU(includePerCore: true)
        sampleMemory()
        sampleNetwork()
        sampleGPU()
        sampleDisk(forceVolumes: true)
        sampleBattery()
        sampleSensors()
        sampleProcesses()
        fans.refresh()
        recordMenuHistory()
        publishMenu()
    }

    /// Recent numbers for the cards whose hidden cadence has a long gap:
    /// per-core CPU, disk rates and process CPU deltas.
    private func refreshQuick() {
        tick &+= 1
        sampleCPU(includePerCore: true)
        sampleMemory()
        sampleNetwork()
        sampleGPU()
        sampleDisk(forceVolumes: false)
        sampleProcesses()
        recordMenuHistory()
        publishMenu()
    }

    private func refresh() {
        guard started, pauseReasons.isEmpty else { return }
        tick &+= 1

        if isDashboardVisible {
            sampleCPU(includePerCore: true)
            sampleMemory()
            sampleNetwork()
            recordMenuHistory()
            publishMenu()

            sampleGPU()
            if tick % 2 == 0 { sampleDisk(forceVolumes: false) }
            if tick % 5 == 0 { sampleBattery(); sampleSensors(); fans.refresh() }
            if tick % 3 == 0 { sampleProcesses() }
        } else {
            // Closed: only the menu label is visible. Read its two cheap
            // sources and keep Combine/SwiftUI completely idle. Every hidden
            // tick is 5 s, so per-core gets a recent baseline for free.
            let cpuSnap = cpuReader.sample(includePerCore: true)
            let netSnap = netReader.sample()
            menu.update(cpu: cpuSnap.average, down: netSnap.downRate, up: netSnap.upRate)

            // Slow fallback: if visibility detection ever misses, the popup
            // still receives data instead of freezing on stale values.
            if tick % 2 == 0 { // 10 s
                if cpuSnap != cpu { cpu = cpuSnap }
                sampleMemory()
                if netSnap != network { network = netSnap }
                sampleGPU()
                sampleDisk(forceVolumes: false)
                recordMenuHistory()
            }
            if tick % 6 == 0 { sampleSensors(); fans.refresh() } // 30 s
            if tick % 12 == 0 { sampleBattery(); sampleProcesses() } // 60 s
        }

        // Time-based so the check still lands 6 h apart even though the timer
        // switches between 1 s and 5 s cadences.
        if let last = lastUpdateCheck {
            if Date().timeIntervalSince(last) >= 21_600 { scheduleUpdateCheck() }
        } else {
            scheduleUpdateCheck()
        }
    }

    private func sampleCPU(includePerCore: Bool) {
        let next = cpuReader.sample(includePerCore: includePerCore)
        if next != cpu { cpu = next }
    }

    private func sampleMemory() {
        let next = memReader.sample()
        if next != memory { memory = next }
    }

    private func sampleNetwork() {
        let next = netReader.sample()
        if next != network { network = next }
    }

    private func sampleGPU() {
        let next = gpuReader.sample()
        if next != gpu { gpu = next }
        if let u = next.bestUtilization { push(&gpuHistory, u) }
    }

    private func sampleDisk(forceVolumes: Bool) {
        let next = diskReader.sample(forceVolumes: forceVolumes)
        if next != disk { disk = next }
    }

    private func sampleBattery() {
        let next = batteryReader.sample()
        if next != battery { battery = next }
    }

    private func sampleSensors() {
        let next = sensorReader.sample()
        if next != sensors { sensors = next }
    }

    private func sampleProcesses() {
        let next = procReader.sampleTop()
        if next != topProcesses { topProcesses = next }
    }

    private func recordMenuHistory() {
        push(&cpuHistory, cpu.average)
        push(&memHistory, memory.usage)
        push(&downHistory, network.downRate)
        push(&upHistory, network.upRate)
    }

    private func publishMenu() {
        menu.update(cpu: cpu.average, down: network.downRate, up: network.upRate)
    }

    private func push(_ arr: inout [Double], _ v: Double) {
        arr.append(v)
        if arr.count > 60 { arr.removeFirst(arr.count - 60) }
    }

    // MARK: - Timer

    private func startTimer() {
        guard timer == nil, started, pauseReasons.isEmpty else { return }
        let interval = timerInterval
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        t.tolerance = interval * 0.1 // let the system coalesce wakeups
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Swap 1 s <-> 5 s cadence when the popup opens or closes.
    private func restartTimer() {
        timer?.invalidate()
        timer = nil
        startTimer()
    }

    private func pauseSampling(_ reason: String) {
        let wasEmpty = pauseReasons.isEmpty
        pauseReasons.insert(reason)
        guard wasEmpty else { return }
        // If the display/session is going away, the popup is gone too.
        isDashboardVisible = false
        timer?.invalidate()
        timer = nil
        ipTask?.cancel()
        ipTask = nil
        netReader.persist(force: true)
    }

    private func resumeSampling(_ reason: String) {
        let hadReason = pauseReasons.remove(reason) != nil
        guard hadReason, pauseReasons.isEmpty else { return }
        refreshMenuData()
        startTimer()
    }

    private func observePowerEvents() {
        let ws = NSWorkspace.shared.notificationCenter
        func observe(_ name: NSNotification.Name, _ reason: String, paused: Bool) {
            let token = ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    if paused { self?.pauseSampling(reason) } else { self?.resumeSampling(reason) }
                }
            }
            observers.append(token)
        }
        observe(NSWorkspace.willSleepNotification, "sleep", paused: true)
        observe(NSWorkspace.didWakeNotification, "sleep", paused: false)
        observe(NSWorkspace.screensDidSleepNotification, "screens", paused: true)
        observe(NSWorkspace.screensDidWakeNotification, "screens", paused: false)
        observe(NSWorkspace.sessionDidResignActiveNotification, "session", paused: true)
        observe(NSWorkspace.sessionDidBecomeActiveNotification, "session", paused: false)
    }

    // MARK: - Public IP (on demand, stale after 30 minutes)

    private func refreshPublicIPIfNeeded() {
        guard isDashboardVisible, !ipFetchInFlight else { return }
        let now = Date()
        if let attempt = lastIPAttempt, now.timeIntervalSince(attempt) < 300 { return }
        if let success = lastIPSuccess, now.timeIntervalSince(success) < 1_800 { return }
        ipFetchInFlight = true
        lastIPAttempt = now
        ipTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.ipFetchInFlight = false }
            await self.fetchPublicIP()
        }
    }

    private func fetchPublicIP() async {
        guard let url = URL(string: "https://api.ipify.org") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        req.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            guard !Task.isCancelled else { return }
            if let ip = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !ip.isEmpty, ip.count < 64 {
                publicIP = ip
                lastIPSuccess = Date()
            }
        } catch { /* offline — leave the last value (or nil) */ }
    }

    // MARK: - Updates

    private func scheduleUpdateCheck() {
        updateTask?.cancel()
        lastUpdateCheck = Date()
        updateTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            await self?.performUpdateCheck()
        }
    }

    private func performUpdateCheck() async {
        let result = await updateChecker.check(currentVersion: appVersion)
        guard !Task.isCancelled else { return }
        if result != update { update = result }
    }

    /// Banner visibility: available, and the user hasn't hit Later on it.
    func shouldShowUpdate(_ version: String) -> Bool {
        UserDefaults.standard.string(forKey: skippedUpdateKey) != version
    }

    func skipUpdate(_ version: String) {
        UserDefaults.standard.set(version, forKey: skippedUpdateKey)
    }

    /// Called from the Quit button so lifetime network totals land on disk
    /// before the process exits (the timer's 30s flush may be mid-cycle).
    func prepareForTermination() {
        netReader.persist(force: true)
    }
}