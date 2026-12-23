import Foundation
import Darwin
import CoreGraphics

/// The Mac's 0x51 statusSnapshot, in the Windows host's shape
/// (StatusSnapshotWire): pc, disks, tailscale, alerts. Built only while a
/// phone is subscribed; each call is a few syscalls.
final class MacStatus {
    private var lastTicks: (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)?
    private var tailscaleCache: (at: Date, value: [String: Any]?) = (.distantPast, nil)

    func snapshot() -> [String: Any] {
        var pc: [String: Any] = [
            "name": Host.current().localizedName ?? "Mac",
            "locked": MacSystem.screenLocked,
            "uptimeSeconds": ProcessInfo.processInfo.systemUptime,
        ]
        if let any = CGEventType(rawValue: ~0) {   // kCGAnyInputEventType
            let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
            if idle.isFinite { pc["idleSeconds"] = idle }
        }
        if let cpu = cpuPercent() { pc["cpuPercent"] = cpu }
        let mem = memory()
        pc["ramTotalBytes"] = Double(mem.total)
        pc["ramUsedBytes"] = Double(mem.used)

        var out: [String: Any] = ["pc": pc]
        var alerts: [String] = []
        if let d = disk() {
            out["disks"] = [["drive": "Mac", "freeBytes": d.free, "totalBytes": d.total]]
            if d.free < 25 * 1_073_741_824 { alerts.append("The Mac has under 25 GiB free") }
        }
        switch MacStatus.pressureLevel() {
        case 4: alerts.append("Memory pressure on the Mac is critical")
        case 2: alerts.append("Memory pressure on the Mac is high")
        default: break
        }
        if !MacSystem.screenRecordingGranted {
            alerts.append("Screen Recording is off for CWB Remote Host: no picture until it is allowed in System Settings")
        }
        if !MacSystem.accessibilityGranted {
            alerts.append("Accessibility is off for CWB Remote Host: taps and keys are ignored until it is allowed")
        }
        if let ts = tailscale() { out["tailscale"] = ts }
        out["alerts"] = alerts
        return out
    }

    /// Whole-machine CPU use since the previous call.
    func cpuPercent() -> Double? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let t = (user: UInt64(info.cpu_ticks.0), system: UInt64(info.cpu_ticks.1),
                 idle: UInt64(info.cpu_ticks.2), nice: UInt64(info.cpu_ticks.3))
        defer { lastTicks = t }
        guard let p = lastTicks else { return nil }
        let busy = Double((t.user &- p.user) + (t.system &- p.system) + (t.nice &- p.nice))
        let all = busy + Double(t.idle &- p.idle)
        return all > 0 ? (busy / all * 1000).rounded() / 10 : nil
    }

    /// Used = active + wired + compressed (what Activity Monitor calls memory used, roughly).
    func memory() -> (total: UInt64, used: UInt64) {
        let total = ProcessInfo.processInfo.physicalMemory
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return (total, 0) }
        let page = UInt64(vm_kernel_page_size)
        let used = (UInt64(stats.active_count) + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * page
        return (total, min(used, total))
    }

    func disk() -> (free: Double, total: Double)? {
        let url = URL(fileURLWithPath: "/")
        guard let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]),
              let free = v.volumeAvailableCapacityForImportantUsage, let total = v.volumeTotalCapacity else { return nil }
        return (Double(free), Double(total))
    }

    /// kern.memorystatus_vm_pressure_level: 1 normal, 2 warning, 4 critical.
    static func pressureLevel() -> Int {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return 0 }
        return Int(level)
    }

    /// Tailscale's state, read at most once a minute.
    func tailscale() -> [String: Any]? {
        if Date().timeIntervalSince(tailscaleCache.at) < 60 { return tailscaleCache.value }
        var value: [String: Any]?
        let cli = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
        if FileManager.default.isExecutableFile(atPath: cli),
           let out = SystemCommand.run(cli, ["status", "--json", "--peers=false"], timeout: 8)?.stdout,
           let json = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any] {
            var v: [String: Any] = [:]
            if let s = json["BackendState"] as? String { v["backendState"] = s }
            if let me = json["Self"] as? [String: Any], let online = me["Online"] as? Bool { v["online"] = online }
            value = v.isEmpty ? nil : v
        }
        tailscaleCache = (Date(), value)
        return value
    }
}
