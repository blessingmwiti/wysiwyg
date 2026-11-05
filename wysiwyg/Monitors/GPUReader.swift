import Foundation
import IOKit
import Metal

/// GPU utilization from IOKit `IOAccelerator` performance statistics.
/// Public IOKit only — no private frameworks, no sudo. Works for Apple
/// Silicon (AGX), Intel iGPU and AMD dGPUs; VMs without an accelerator
/// report `.unavailable` honestly.
///
/// Multi-GPU Macs (Intel iGPU + AMD dGPU, eGPU) expose one IOAccelerator
/// per device — we return all of them and flag the discrete / fastest one
/// as Performance, the rest as Standard (integrated/efficiency).
///
/// Energy: accelerator services are discovered once a minute and kept
/// alive; each sample reads just the `PerformanceStatistics` property.
/// Metal is touched lazily, only if the registry has no model name.
final class GPUReader {
    struct Device: Equatable {
        let name: String
        /// 0...1 overall (max of device/renderer/tiler counters)
        let utilization: Double
        /// 0...1 split when the firmware exposes them (Apple Silicon AGX)
        let rendererUtil: Double?
        let tilerUtil: Double?
        let temperatureC: Double?
        /// true = Performance (discrete/fastest), false = Standard/integrated
        let isPerformance: Bool
    }

    enum State: Equatable {
        case available(devices: [Device])
        case unavailable(reason: String)

        /// Highest utilization across devices — drives the sparkline + menu label.
        var bestUtilization: Double? {
            guard case .available(let devices) = self else { return nil }
            return devices.map(\.utilization).max()
        }

        var performanceDevices: [Device] {
            guard case .available(let devices) = self else { return [] }
            return devices.filter(\.isPerformance)
        }

        var standardDevices: [Device] {
            guard case .available(let devices) = self else { return [] }
            return devices.filter { !$0.isPerformance }
        }
    }

    private struct Service {
        let service: io_service_t
    }

    private var services: [Service] = []
    private var nextDiscovery = Date.distantPast
    private var lastReason = "No GPU counters on this Mac"
    private let discoveryInterval: TimeInterval = 60
    /// Only initialized when a device doesn't expose its own model string.
    private lazy var fallbackName: String = MTLCreateSystemDefaultDevice()?.name ?? "GPU"

    deinit {
        services.forEach { IOObjectRelease($0.service) }
    }

    func sample() -> State {
        let now = Date()
        if services.isEmpty || now >= nextDiscovery {
            discover()
        }
        guard !services.isEmpty else { return .unavailable(reason: lastReason) }

        struct Raw {
            let name: String
            let util: Double?
            let renderer: Double?
            let tiler: Double?
            let temp: Double?
        }
        var raws: [Raw] = []
        raws.reserveCapacity(services.count)
        for entry in services {
            guard let stats = Self.performanceStats(of: entry.service) else { continue }
            let (overall, renderer, tiler) = Self.utilization(from: stats)
            let name = (stats["model"] as? String) ?? fallbackName
            var temp: Double?
            if let t = (stats["Temperature(C)"] as? NSNumber)?.intValue, t > 0, t < 130 {
                temp = Double(t)
            }
            raws.append(Raw(name: name, util: overall, renderer: renderer, tiler: tiler, temp: temp))
        }

        guard !raws.isEmpty else {
            lastReason = "No GPU counters on this Mac"
            return .unavailable(reason: lastReason)
        }

        // Classify: discrete markers win; otherwise the busiest device is Performance.
        let discreteMarkers = ["amd", "radeon", "nvidia", "geforce", "discrete", "external", "egpu"]
        let hasDiscreteHint = raws.contains { r in
            discreteMarkers.contains { r.name.lowercased().contains($0) }
        }
        let maxUtil = raws.compactMap(\.util).max() ?? 0
        let firstMaxIndex = raws.firstIndex(where: { ($0.util ?? 0) >= maxUtil })

        var devices: [Device] = raws.enumerated().map { idx, r in
            let u = min(1, max(0, r.util ?? 0))
            let isPerf: Bool
            if raws.count == 1 {
                isPerf = true
            } else if hasDiscreteHint {
                isPerf = discreteMarkers.contains { r.name.lowercased().contains($0) }
            } else {
                // No naming hint: fastest device is the Performance one.
                // Ties (e.g. all idle at 0) -> first device wins so the UI is stable.
                isPerf = idx == firstMaxIndex
            }
            return Device(name: r.name, utilization: u,
                          rendererUtil: r.renderer, tilerUtil: r.tiler,
                          temperatureC: r.temp, isPerformance: isPerf)
        }
        // Performance first for a stable UI order.
        devices.sort { ($0.isPerformance ? 0 : 1, $0.name) < ($1.isPerformance ? 0 : 1, $1.name) }
        return .available(devices: devices)
    }

    /// Cache accelerator services; read only their stats on each sample.
    private func discover() {
        services.forEach { IOObjectRelease($0.service) }
        services.removeAll(keepingCapacity: true)
        nextDiscovery = Date().addingTimeInterval(discoveryInterval)

        let matching = IOServiceMatching("IOAccelerator")
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            lastReason = "IORegistry unavailable"
            return
        }
        defer { IOObjectRelease(iterator) }
        var service = IOIteratorNext(iterator)
        while service != 0 {
            // Keep one reference for the cache; release the iterator's reference.
            IOObjectRetain(service)
            services.append(Service(service: service))
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        if services.isEmpty { lastReason = "No GPU counters on this Mac" }
    }

    private static func performanceStats(of service: io_service_t) -> [String: Any]? {
        guard let unmanaged = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        return unmanaged.takeRetainedValue() as? [String: Any]
    }

    /// Returns (overall, renderer, tiler) as 0...1 fractions.
    private static func utilization(from stats: [String: Any]) -> (Double?, Double?, Double?) {
        let num = { (k: String) -> Int? in (stats[k] as? NSNumber)?.intValue }
        let frac = { (v: Int) -> Double in Double(min(100, max(0, v))) / 100 }
        let renderer = num("Renderer Utilization %").map(frac)
        let tiler = num("Tiler Utilization %").map(frac)
        if let v = num("Device Utilization %") ?? num("GPU Activity(%)") {
            return (frac(v), renderer, tiler)
        }
        if renderer != nil || tiler != nil {
            let overall = max(renderer ?? 0, tiler ?? 0)
            return (overall, renderer, tiler)
        }
        return (nil, renderer, tiler)
    }
}