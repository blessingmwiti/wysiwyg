import Foundation
import IOKit

/// Temperature + power readings via AppleSMC. Read-only, no sudo, no helper.
///
/// What we learned probing real hardware (Apple M5, 2779 SMC keys):
/// - Intel temps are `sp78` (big-endian fixed point); Apple Silicon temps
///   are `flt ` (LITTLE-endian float, e.g. Tp00 = 0x422A8000 = ~42.6°C).
/// - Key names differ per generation (TC0P on Intel, Tp0x/Tg0x/Ts0x on M5),
///   so we discover working keys on first sample and cache them.
/// - Power meters (watts, `flt `-LE) live under P-keys. PSTR is the
///   board-level system total (attested by powermetrics-class tooling);
///   PDTR/PHPC/PHPS/PMVR/PMVC/PPMR/PPBR are workload-correlated rails
///   (DAC'24) shown under their key names — honest labels, no guessing.
/// Nothing answers -> `.isAvailable == false` and the UI says so.
///
/// Energy: one persistent AppleSMC connection with the shared metadata
/// cache, and the unused fan readings (never displayed) were removed.
final class SensorReader {
    struct Reading: Equatable, Identifiable {
        let label: String
        var id: String { label }
        let valueText: String
        let kind: Kind
        enum Kind { case temp, fan, power }
    }

    struct Snapshot: Equatable {
        let readings: [Reading]
        var temps: [Reading] { readings.filter { $0.kind == .temp } }
        var fans: [Reading] { readings.filter { $0.kind == .fan } }
        var powers: [Reading] { readings.filter { $0.kind == .power } }
        var isAvailable: Bool { !readings.isEmpty }
    }

    // Candidate keys per category, M5/M1-gen first, Intel fallback.
    private let cpuCandidates = [
        "Tp00", "Tp01", "Tp04", "Tp05", "Tp09", "Tp0C", "Tp0D", "Tp0G", "Tp0H",
        "Tp0L", "Tp0O", "Tp0P", "Tp0R", "Tp0T", "Tp0X", "Tp0a", "Tp0p", "Tp0u",
        "Tp0y", "Tp12", "Tp16", "Tp1E",
        "TC0P", "TC0c", "TC0D", "TC1C", "TC2C", "TCAD", "Tm0P"
    ]
    private let gpuCandidates = [
        "Tg04", "Tg0C", "Tg0G", "Tg0K", "Tg0O", "Tg0R", "Tg0U", "Tg0X", "Tg0d",
        "Tg0g", "Tg0j", "Tg0m", "Tg0p", "Tg12", "Tg16", "Tg1A", "Tg1I", "Tg1M",
        "Tg1Y", "Tg1c", "Tg1g", "Tg1o", "Tg1s",
        "TG0P", "TG0D", "TGDD", "TCGC", "Tg0P"
    ]

    // Discovered on first successful sample; nil = not yet discovered.
    private var cpuKeys: [String]?
    private var gpuKeys: [String]?
    private var powerKeys: [String]?
    private var discoveryDone = false
    private var hadReadings = false
    private var connection: FanSMCConnection?

    /// Friendly names for attested keys; anything else shows its key name.
    private let powerLabels = ["PSTR": "System"]

    // Power meters validated live on M5 (all `flt `-LE watts at idle:
    // PSTR 6.7, PDTR ~0, PHPC 4.7, PHPS 3.2, PMVR 8.5, PMVC 8.0,
    // PPMR 5.5, PPBR 10.8). The M1/M2 set from DAC'24 overlaps, so this
    // list travels across Apple Silicon; absent keys are skipped.
    private let powerCandidates = [
        "PSTR", "PDTR", "PHPC", "PHPS", "PMVR", "PMVC", "PPMR", "PPBR"
    ]

    deinit {
        connection?.close()
    }

    func sample() -> Snapshot {
        guard let smc = connect() else { return Snapshot(readings: []) }
        var out = read(smc)
        if out.isEmpty, discoveryDone, hadReadings {
            // Stale handle after sleep/wake: reconnect once and rediscover.
            connection?.close()
            connection = nil
            discoveryDone = false
            cpuKeys = nil
            gpuKeys = nil
            powerKeys = nil
            guard let fresh = connect() else { return Snapshot(readings: []) }
            out = read(fresh)
        }
        if !out.isEmpty { hadReadings = true }
        return Snapshot(readings: out)
    }

    private func connect() -> FanSMCConnection? {
        if let connection { return connection }
        guard let smc = FanSMCConnection.open() else { return nil }
        connection = smc
        return smc
    }

    private func read(_ smc: FanSMCConnection) -> [Reading] {
        var out: [Reading] = []

        if !discoveryDone {
            cpuKeys = smc.discoverTemperatureKeys(from: cpuCandidates, max: 8)
            gpuKeys = smc.discoverTemperatureKeys(from: gpuCandidates, max: 6)
            powerKeys = smc.discoverPowerKeys(from: powerCandidates, max: 8)
            discoveryDone = true
        }

        if let keys = cpuKeys, !keys.isEmpty {
            let temps = keys.compactMap { smc.temperature(forKey: $0) }
            if let max = temps.max() {
                out.append(Reading(label: "CPU", valueText: String(format: "%.0f°C", max), kind: .temp))
            }
        }
        if let keys = gpuKeys, !keys.isEmpty {
            let temps = keys.compactMap { smc.temperature(forKey: $0) }
            if let max = temps.max() {
                out.append(Reading(label: "GPU", valueText: String(format: "%.0f°C", max), kind: .temp))
            }
        }
        for key in powerKeys ?? [] {
            if let w = smc.power(forKey: key) {
                let label = powerLabels[key] ?? key
                out.append(Reading(label: label, valueText: String(format: "%.1f W", w), kind: .power))
            }
        }
        return out
    }
}

// MARK: - Sensor decoders (shared SMC client, shared metadata cache)

extension FanSMCConnection {
    /// Any supported temp encoding (Intel sp78, Silicon flt-LE). Nil if absent/garbage.
    func temperature(forKey key: String) -> Double? {
        guard let val = readKey(key), val.dataSize >= 2 else { return nil }
        let b = val.bytes
        let c: Double?
        switch val.dataType {
        case "sp78":
            let raw = Int16(bitPattern: UInt16(b[0]) << 8 | UInt16(b[1]))
            c = Double(raw) / 256.0
        case "flt ":
            guard val.dataSize >= 4 else { return nil }
            // Apple Silicon stores flt little-endian.
            let bits = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
            c = Double(Float(bitPattern: bits))
        default:
            return nil
        }
        guard let c, c > -40, c < 130 else { return nil }
        return c
    }

    /// Power meters in watts (`flt `-LE). Nil if absent or implausible.
    func power(forKey key: String) -> Double? {
        guard let val = readKey(key), val.dataSize >= 4, val.dataType == "flt " else { return nil }
        let b = val.bytes
        let bits = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
        let w = Double(Float(bitPattern: bits))
        guard w.isFinite, w >= 0, w < 1500 else { return nil }
        return w
    }

    func discoverTemperatureKeys(from candidates: [String], max: Int) -> [String] {
        var keys: [String] = []
        keys.reserveCapacity(max)
        for key in candidates {
            if keys.count >= max { break }
            if temperature(forKey: key) != nil { keys.append(key) }
        }
        return keys
    }

    func discoverPowerKeys(from candidates: [String], max: Int) -> [String] {
        var keys: [String] = []
        keys.reserveCapacity(max)
        for key in candidates {
            if keys.count >= max { break }
            if power(forKey: key) != nil { keys.append(key) }
        }
        return keys
    }
}