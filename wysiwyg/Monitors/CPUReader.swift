import Foundation
import Darwin

/// CPU usage via Mach. No sudo, works on Intel + Silicon.
///
/// Two paths, chosen by the caller:
/// - Aggregate (default): one `host_statistics(HOST_CPU_LOAD_INFO)` call.
///   No allocations, no per-core work — this is all the menu-bar label needs.
/// - Per-core: `host_processor_info`, used only while the dashboard is open
///   (and occasionally while it is closed so the bars have a fresh baseline).
final class CPUReader {
    struct Snapshot: Equatable {
        /// 0...1 average across all logical CPUs
        let average: Double
        /// 0...1 per logical CPU
        let perCore: [Double]
        /// 0...1 user / system split of total busy time
        let user: Double
        let system: Double
        /// Cluster split (Apple Silicon). Intel: hasClusters == false, eCount == 0.
        /// perCore ordering assumption: E cores first (low CPU ids), then P cores.
        let eAverage: Double
        let pAverage: Double
        let eCount: Int
        let pCount: Int
        var hasClusters: Bool { eCount > 0 && pCount > 0 }
        /// 0...1 values for the E cluster slice of perCore
        var eCores: [Double] {
            guard hasClusters, perCore.count >= eCount else { return [] }
            return Array(perCore.prefix(eCount))
        }
        /// 0...1 values for the P cluster slice of perCore
        var pCores: [Double] {
            guard hasClusters, perCore.count >= eCount else { return [] }
            return Array(perCore.dropFirst(eCount))
        }
    }

    /// Flat per-core tick history: 4 counters per logical CPU.
    private var previousPerCore: [Int] = []
    private var previousTotals: [UInt64] = []
    /// Last known per-core values, reused on aggregate-only ticks so the UI
    /// never flickers to an empty grid if a full sample is skipped.
    private var lastPerCore: [Double] = []
    private var lastEAverage: Double = 0
    private var lastPAverage: Double = 0
    private(set) var logicalCount: Int = max(1, Sysctl.int("hw.logicalcpu") ?? ProcessInfo.processInfo.processorCount)
    /// Cached E/P logical counts; refreshed lazily (stable per boot).
    private var cachedECount: Int?
    private var cachedPCount: Int?

    private func clusterCounts(totalLogical: Int) -> (e: Int, p: Int) {
        if let e = cachedECount, let p = cachedPCount { return (e, p) }
        let clusters = SystemInfo.cpuClusters(fallbackPhysical: totalLogical)
        // Sysctl reports logical per level; clamp so e+p == total when sane.
        var e = clusters.efficiency, p = clusters.performance
        if e + p != totalLogical, e + p > 0, totalLogical > 0 {
            if e <= totalLogical, p <= totalLogical {
                // Clamp P to the remainder so prefix(e) + dropFirst(e) covers all cores.
                p = max(0, totalLogical - e)
                if e + p != totalLogical { e = max(0, totalLogical - p) }
            } else {
                e = 0; p = totalLogical
            }
        }
        // No usable split (Intel, VMs) -> single group so the UI falls back
        // to the plain per-thread grid.
        if e == 0 || p == 0 { e = 0; p = totalLogical }
        cachedECount = e; cachedPCount = p
        return (e, p)
    }

    // MARK: - Aggregate (cheap)

    private static func aggregateTicks() -> (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return (UInt64(info.cpu_ticks.0), UInt64(info.cpu_ticks.1),
                UInt64(info.cpu_ticks.2), UInt64(info.cpu_ticks.3))
    }

    // MARK: - Sample

    func sample(includePerCore: Bool = true) -> Snapshot {
        var userFrac = 0.0, sysFrac = 0.0, busyFrac = 0.0
        if let totals = Self.aggregateTicks() {
            if previousTotals.count == 4 {
                let du = totals.user >= previousTotals[0] ? totals.user - previousTotals[0] : 0
                let ds = totals.system >= previousTotals[1] ? totals.system - previousTotals[1] : 0
                let di = totals.idle >= previousTotals[2] ? totals.idle - previousTotals[2] : 0
                let dn = totals.nice >= previousTotals[3] ? totals.nice - previousTotals[3] : 0
                let total = du + ds + di + dn
                if total > 0 {
                    userFrac = Double(du + dn) / Double(total)
                    sysFrac = Double(ds) / Double(total)
                    busyFrac = Double(du + ds + dn) / Double(total)
                }
            }
            previousTotals = [totals.user, totals.system, totals.idle, totals.nice]
        }

        let (eCount, pCount) = clusterCounts(totalLogical: logicalCount)
        guard includePerCore else {
            return Snapshot(average: min(1, max(0, busyFrac)),
                            perCore: lastPerCore,
                            user: min(1, max(0, userFrac)), system: min(1, max(0, sysFrac)),
                            eAverage: lastEAverage, pAverage: lastPAverage,
                            eCount: eCount, pCount: pCount)
        }

        var cpuCount: natural_t = 0
        var info: processor_info_array_t!
        var infoCount: mach_msg_type_number_t = 0

        let kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &cpuCount, &info, &infoCount)
        guard kr == KERN_SUCCESS, let cpuInfo = info else {
            let scale = busyFrac > 0 ? busyFrac : (userFrac + sysFrac)
            return Snapshot(average: min(1, max(0, scale)),
                            perCore: lastPerCore.isEmpty ? Array(repeating: 0, count: logicalCount) : lastPerCore,
                            user: userFrac, system: sysFrac,
                            eAverage: lastEAverage, pAverage: lastPAverage,
                            eCount: eCount, pCount: pCount)
        }
        defer {
            // Memory returned by host_processor_info must be released.
            let size = vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: cpuInfo), size)
        }

        let n = Int(cpuCount)
        logicalCount = n
        let states = Int(CPU_STATE_MAX)
        var cur: [Int] = []
        cur.reserveCapacity(n * states)
        var perCore: [Double] = []
        perCore.reserveCapacity(n)

        let havePrevious = previousPerCore.count == n * states
        for i in 0..<n {
            let base = states * i
            let u = Int(cpuInfo[base + Int(CPU_STATE_USER)])
            let s = Int(cpuInfo[base + Int(CPU_STATE_SYSTEM)])
            let idle = Int(cpuInfo[base + Int(CPU_STATE_IDLE)])
            let nice = Int(cpuInfo[base + Int(CPU_STATE_NICE)])
            cur.append(contentsOf: [u, s, idle, nice])

            if havePrevious {
                let pBase = states * i
                let du = max(0, u - previousPerCore[pBase])
                let ds = max(0, s - previousPerCore[pBase + 1])
                let di = max(0, idle - previousPerCore[pBase + 2])
                let dn = max(0, nice - previousPerCore[pBase + 3])
                let total = du + ds + di + dn
                perCore.append(total > 0 ? Double(total - di) / Double(total) : 0)
            } else {
                perCore.append(0)
            }
        }
        previousPerCore = cur
        lastPerCore = perCore

        let coresAvg = perCore.isEmpty ? busyFrac : perCore.reduce(0, +) / Double(perCore.count)
        let average = busyFrac > 0 ? busyFrac : coresAvg
        let eAvg: Double = {
            guard eCount > 0, perCore.count >= eCount else { return 0 }
            let slice = perCore.prefix(eCount)
            return slice.reduce(0, +) / Double(max(1, slice.count))
        }()
        let pAvg: Double = {
            guard pCount > 0, perCore.count >= eCount else { return 0 }
            let slice = perCore.dropFirst(eCount)
            guard !slice.isEmpty else { return 0 }
            return slice.reduce(0, +) / Double(slice.count)
        }()
        lastEAverage = eAvg
        lastPAverage = pAvg

        return Snapshot(average: min(1, max(0, average)), perCore: perCore, user: userFrac, system: sysFrac,
                        eAverage: min(1, max(0, eAvg)), pAverage: min(1, max(0, pAvg)),
                        eCount: eCount, pCount: pCount)
    }
}