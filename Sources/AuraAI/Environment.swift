import Foundation
import IOKit.ps
import Network

struct Machine: Sendable {
    var lowPower = false
    var batteryPercent: Int?
    var overload = false
    var availableBytes = UInt64.max
    var physicalBytes = UInt64.max

    var conserve: Bool { lowPower || (batteryPercent ?? 100) < 25 || overload }

    static func snapshot() -> Self {
        let info = ProcessInfo.processInfo
        var machine = Machine(lowPower: info.isLowPowerModeEnabled, physicalBytes: info.physicalMemory)
        if let power = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           IOPSGetProvidingPowerSourceType(power)?.takeUnretainedValue() as String? == kIOPSBatteryPowerValue,
           let sources = IOPSCopyPowerSourcesList(power)?.takeRetainedValue() as? [[String: Any]] {
            machine.batteryPercent = sources.first?[kIOPSCurrentCapacityKey] as? Int
        }
        var load = 0.0
        machine.overload = info.thermalState == .serious || info.thermalState == .critical ||
            (getloadavg(&load, 1) == 1 && load > Double(info.activeProcessorCount) * 0.9)
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let status = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        if status == KERN_SUCCESS {
            // File-backed pages (including already cached model weights) can be reclaimed.
            machine.availableBytes = (UInt64(stats.free_count) + UInt64(stats.external_page_count)) * UInt64(getpagesize())
        }
        return machine
    }

    static func connected() async -> Bool {
        let path = NWPathMonitor()
        let updates = AsyncStream<Bool>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            path.pathUpdateHandler = { status in
                continuation.yield(status.status == .satisfied)
                continuation.finish()
            }
            path.start(queue: .global(qos: .utility))
        }
        defer { path.cancel() }
        for await online in updates { return online }
        return false
    }
}

struct Runtime: Sendable {
    var device: @Sendable () -> Machine = Machine.snapshot
    var online: @Sendable () async -> Bool = Machine.connected
    var appleAvailable: @Sendable (Bool) -> Bool = { russian in
        AIEngine.appleAvailable && (!russian || AIEngine.appleRussian)
    }
}
