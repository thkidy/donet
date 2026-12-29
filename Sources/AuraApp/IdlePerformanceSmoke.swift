import AppKit
import Darwin

/// Same process as the actual app. Called only by --ui-test --ui-performance
/// in an isolated synthetic profile; no real global hotkey or microphone.
@MainActor enum IdlePerformanceSmoke {
    private static func cpuSeconds() -> Double? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }
    private static func footprint() -> UInt64? {
        var vm = task_vm_info_data_t()
        let size = MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(size)
        let rc = withUnsafeMutablePointer(to: &vm) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: size) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return rc == KERN_SUCCESS ? vm.phys_footprint : nil
    }
    static func run(showAndFlush: () -> Bool, hide: () -> Void) async -> Bool {
        try? await Task.sleep(for: .seconds(5))
        guard let cpu0 = cpuSeconds(), let baseline = footprint() else { return false }
        let start = CACurrentMediaTime()
        var mem = [baseline]
        for _ in 0..<60 {
            try? await Task.sleep(for: .seconds(1))
            guard let value = footprint() else { return false }
            mem.append(value)
        }
        guard let cpu1 = cpuSeconds() else { return false }
        let elapsed = CACurrentMediaTime() - start
        let cpu = 100 * (cpu1 - cpu0) / elapsed
        let mb = 1_000_000.0
        print(String(format:"Idle perf: sample %.2f s, CPU %.3f%% of one core, phys_footprint MB decimal first %.2f median %.2f max %.2f; closed main window retained; no model loaded",
                     elapsed, cpu, Double(mem[0])/mb, Double(mem.sorted()[mem.count/2])/mb, Double(mem.max()!)/mb))
        var clicks: [Double] = []
        for _ in 0..<20 {
            let t = CACurrentMediaTime()
            guard showAndFlush() else { return false }
            clicks.append((CACurrentMediaTime() - t)*1000)
            hide()
            try? await Task.sleep(for: .milliseconds(75))
        }
        let warm = clicks.dropFirst().sorted()
        print(String(format:"Panel perf: callback-to-order/display/flush ms first %.2f; %d subsequent median %.2f p95 %.2f max %.2f; not hardware key or compositor latency",
                     clicks[0], warm.count, warm[warm.count/2], warm[Int(ceil(0.95*Double(warm.count)))-1], warm.last!))
        return true
    }
}
