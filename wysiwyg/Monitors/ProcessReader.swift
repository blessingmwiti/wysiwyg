import Foundation
import Darwin

/// Top processes by CPU / memory via libproc. No sudo, no subprocess,
/// Intel + Silicon. CPU% is normalized so 100% = all cores busy.
///
/// Energy: one `PROC_PIDTASKALLINFO` call per PID (instead of two), a reused
/// PID buffer, and a cached core count.
final class ProcessReader {
    struct Proc: Equatable, Identifiable {
        let pid: Int32
        let name: String
        /// 0...1 of total machine CPU
        let cpu: Double
        let memoryBytes: UInt64
        var id: Int32 { pid }
    }

    private var previousCPUTime: [Int32: UInt64] = [:]
    private var previousAt: Date?
    private var pidBuffer = [Int32](repeating: 0, count: 4096)
    private let ncpu: Double

    init() {
        ncpu = Double(max(1, Sysctl.int("hw.logicalcpu") ?? ProcessInfo.processInfo.processorCount))
    }

    func sampleTop(limit: Int = 8) -> [Proc] {
        let now = Date()
        let dt: Double? = previousAt.map { now.timeIntervalSince($0) }

        var procs: [Proc] = []
        procs.reserveCapacity(min(pidBuffer.count, 256))
        var curTimes: [Int32: UInt64] = [:]
        curTimes.reserveCapacity(min(pidBuffer.count, 256))

        let bytes = pidBuffer.withUnsafeMutableBytes { ptr -> Int32 in
            proc_listpids(UInt32(PROC_ALL_PIDS), 0, ptr.baseAddress, Int32(ptr.count))
        }
        if bytes > 0 {
            let count = min(Int(bytes) / MemoryLayout<Int32>.size, pidBuffer.count)
            for i in 0..<count {
                let pid = pidBuffer[i]
                guard pid > 0 else { continue }
                var info = proc_taskallinfo()
                let size = Int32(MemoryLayout<proc_taskallinfo>.size)
                let got: Int32 = withUnsafeMutablePointer(to: &info) { ptr in
                    ptr.withMemoryRebound(to: UInt8.self, capacity: Int(size)) { raw in
                        proc_pidinfo(pid, Int32(PROC_PIDTASKALLINFO), 0, raw, size)
                    }
                }
                guard got == size else { continue }

                let commStr = withUnsafeBytes(of: info.pbsd.pbi_comm) { raw -> String in
                    String(bytes: raw.prefix(while: { $0 != 0 }), encoding: .utf8) ?? ""
                }
                let name = commStr.isEmpty ? "pid \(pid)" : commStr
                let cpuTime = info.ptinfo.pti_total_user + info.ptinfo.pti_total_system
                curTimes[pid] = cpuTime

                var cpu = 0.0
                if let dt, dt > 0.05, let prev = previousCPUTime[pid] {
                    let delta: UInt64 = cpuTime >= prev ? cpuTime - prev : 0
                    // pti times are nanoseconds of CPU time.
                    cpu = Double(delta) / (dt * 1_000_000_000 * ncpu)
                }
                procs.append(Proc(pid: pid, name: name, cpu: min(1, max(0, cpu)),
                                  memoryBytes: UInt64(info.ptinfo.pti_resident_size)))
            }
        }

        previousCPUTime = curTimes
        previousAt = now

        // First tick has no deltas — rank by memory so the list isn't empty.
        if dt == nil {
            return procs.sorted { $0.memoryBytes > $1.memoryBytes }.prefix(limit).map { $0 }
        }
        return procs.sorted { $0.cpu > $1.cpu }.prefix(limit).map { $0 }
    }
}