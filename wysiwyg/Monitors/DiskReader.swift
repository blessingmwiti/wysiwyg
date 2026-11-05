import Foundation
import IOKit

/// Disk space for all local volumes + best-effort R/W activity via IOKit.
/// Works on Intel + Silicon, no sudo.
///
/// Energy: the volume list and the per-disk IORegistry counter services are
/// cached (volumes 30 s, services 60 s). Per tick we read only the
/// `Statistics` property of each cached service — a fraction of the cost of
/// walking the registry and copying every property every two seconds.
final class DiskReader {
    struct Volume: Equatable, Identifiable {
        let name: String
        let path: String
        var id: String { path }
        let total: UInt64
        let free: UInt64
        var used: UInt64 { total >= free ? total - free : 0 }
        var usage: Double { total > 0 ? Double(used) / Double(total) : 0 }
    }

    struct Snapshot: Equatable {
        let volumes: [Volume]
        /// bytes/sec, nil when IOKit stats unavailable
        let readRate: Double?
        let writeRate: Double?
        var boot: Volume? { volumes.first }
    }

    private struct Counter {
        let id: UInt64
        let service: io_service_t
    }

    private var prevByID: [UInt64: (read: UInt64, written: UInt64, at: Date)] = [:]
    private var counters: [Counter] = []
    private var nextDiscovery = Date.distantPast
    private var volumeCache: [Volume] = []
    private var nextVolumeRefresh = Date.distantPast
    private var bsdByPath: [String: String] = [:]
    private let volumeInterval: TimeInterval = 30
    private let discoveryInterval: TimeInterval = 60

    deinit {
        counters.forEach { IOObjectRelease($0.service) }
    }

    func sample(forceVolumes: Bool = false) -> Snapshot {
        let volumes = currentVolumes(force: forceVolumes)
        let (readRate, writeRate) = ioRates(volumes: volumes)
        return Snapshot(volumes: volumes, readRate: readRate, writeRate: writeRate)
    }

    // MARK: - Volumes

    private func currentVolumes(force: Bool) -> [Volume] {
        let now = Date()
        if force || volumeCache.isEmpty || now >= nextVolumeRefresh {
            volumeCache = Self.localVolumes()
            nextVolumeRefresh = now.addingTimeInterval(volumeInterval)
            bsdByPath.removeAll(keepingCapacity: true)
            // Remounts can change BSD names, so re-discover counters next tick.
            nextDiscovery = .distantPast
        }
        return volumeCache
    }

    private static func localVolumes() -> [Volume] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeIsLocalKey]
        guard let urls = fm.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) else {
            return [bootVolume()]
        }
        var out: [Volume] = []
        for url in urls {
            guard let vals = try? url.resourceValues(forKeys: Set(keys)),
                  (vals.volumeIsLocal ?? true) == true,
                  let total = vals.volumeTotalCapacity,
                  let avail = vals.volumeAvailableCapacity,
                  total > 0
            else { continue }
            out.append(Volume(
                name: vals.volumeName ?? url.lastPathComponent,
                path: url.path,
                total: UInt64(total),
                free: UInt64(max(0, avail))
            ))
        }
        if out.isEmpty { return [bootVolume()] }
        // Boot volume first.
        out.sort {
            if $0.path == "/" { return true }
            if $1.path == "/" { return false }
            return $0.name < $1.name
        }
        return out
    }

    private static func bootVolume() -> Volume {
        var total: UInt64 = 0, free: UInt64 = 0
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: "/") {
            total = (attrs[.systemSize] as? NSNumber)?.uint64Value ?? 0
            free = (attrs[.systemFreeSize] as? NSNumber)?.uint64Value ?? 0
        }
        return Volume(name: "Macintosh HD", path: "/", total: total, free: free)
    }

    // MARK: - IO activity (best effort)

    private func ioRates(volumes: [Volume]) -> (Double?, Double?) {
        let now = Date()
        if counters.isEmpty || now >= nextDiscovery {
            discoverCounters(volumes: volumes)
        }
        guard !counters.isEmpty else { return (nil, nil) }

        var r = 0.0, w = 0.0, havePrev = false
        var liveIDs = Set<UInt64>()
        liveIDs.reserveCapacity(counters.count)
        for counter in counters {
            guard let st = Self.stats(of: counter.service) else { continue }
            liveIDs.insert(counter.id)
            if let p = prevByID[counter.id] {
                let dt = now.timeIntervalSince(p.at)
                if dt > 0.05 {
                    // Lifetime counters only move forward; anything else is a
                    // reset (reboot) — and rebooted entry IDs are new keys.
                    if st.read >= p.read { r += Double(st.read - p.read) / dt }
                    if st.written >= p.written { w += Double(st.written - p.written) / dt }
                    havePrev = true
                }
            }
            prevByID[counter.id] = (st.read, st.written, now)
        }
        if prevByID.count != liveIDs.count {
            prevByID = prevByID.filter { liveIDs.contains($0.key) }
        }
        return havePrev ? (r, w) : (0, 0)
    }

    /// Whole-disk byte counters, one service per physical disk.
    ///
    /// Method (same as Stats): for each local volume, resolve its BSD node
    /// (statfs, no extra frameworks), walk up the IORegistry chain, and take
    /// the topmost ancestor with live Statistics. The level holding
    /// "Bytes (Read)"/"Bytes (Write)" varies by stack — classic SATA keeps
    /// them on IOBlockStorageDriver, Apple Silicon APFS keeps them on
    /// AppleAPFSContainerScheme — so we probe the chain instead of assuming.
    /// Volumes sharing a disk (APFS volume group) dedupe by entry ID.
    /// All-zero Statistics (idle virtual drivers) are skipped.
    private func discoverCounters(volumes: [Volume]) {
        counters.forEach { IOObjectRelease($0.service) }
        counters.removeAll(keepingCapacity: true)
        nextDiscovery = Date().addingTimeInterval(discoveryInterval)

        var seen = Set<UInt64>()
        for volume in volumes {
            guard let bsd = bsdName(for: volume.path) else { continue }
            var svc: io_service_t = 0
            bsd.withCString { ptr in
                svc = IOServiceGetMatchingService(kIOMainPortDefault,
                                                  IOBSDNameMatching(kIOMainPortDefault, 0, ptr))
            }
            guard svc != 0 else { continue }
            var chain: [io_service_t] = [svc]
            for _ in 0..<10 {
                var parent: io_registry_entry_t = 0
                guard IORegistryEntryGetParentEntry(chain.last!, kIOServicePlane, &parent) == KERN_SUCCESS,
                      parent != 0 else { break }
                chain.append(parent)
            }
            defer { chain.forEach { IOObjectRelease($0) } }
            // Topmost bearer wins (whole-device aggregate over partitions).
            for service in chain.reversed() {
                guard Self.stats(of: service) != nil,
                      let id = Self.entryID(of: service),
                      !seen.contains(id) else { continue }
                seen.insert(id)
                // Keep one reference alive for the cache while we release the chain.
                IOObjectRetain(service)
                counters.append(Counter(id: id, service: service))
                break
            }
        }
    }

    /// Statistics with actual traffic; nil for missing or all-zero counters.
    /// Reads the single property instead of copying the whole registry entry.
    private static func stats(of service: io_service_t) -> (read: UInt64, written: UInt64)? {
        guard let unmanaged = IORegistryEntryCreateCFProperty(service, "Statistics" as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        guard let dict = unmanaged.takeRetainedValue() as? [String: Any] else { return nil }
        let r = (dict["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
        let w = (dict["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
        guard r > 0 || w > 0 else { return nil }
        return (r, w)
    }

    private static func entryID(of service: io_service_t) -> UInt64? {
        var id: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS, id != 0 else { return nil }
        return id
    }

    /// "/dev/disk3s1s1" for a mount path, via statfs (no extra frameworks).
    private func bsdName(for path: String) -> String? {
        if let cached = bsdByPath[path] { return cached }
        var st = statfs()
        guard statfs(path, &st) == 0 else { return nil }
        let size = MemoryLayout.size(ofValue: st.f_mntfromname)
        let full: String = withUnsafePointer(to: &st.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: size) { String(cString: $0) }
        }
        guard full.hasPrefix("/dev/") else { return nil }
        let name = String(full.dropFirst("/dev/".count))
        bsdByPath[path] = name
        return name
    }
}