import AppKit
import CoreServices

/// The stream owns its callback. Queued callbacks do not retain AgentQueue.
private final class ChangeSink: Sendable {
    let changed: @MainActor @Sendable () -> Void
    let prefix: String
    init(_ root: URL, changed: @escaping @MainActor @Sendable () -> Void) {
        self.changed = changed
        prefix = root.path + "/"
    }
}

private func handleFiles(_: ConstFSEventStreamRef, context: UnsafeMutableRawPointer?,
                         count: Int, paths: UnsafeMutableRawPointer,
                         flags: UnsafePointer<FSEventStreamEventFlags>,
                         ids: UnsafePointer<FSEventStreamEventId>) {
    guard let context else { return }
    let sink = Unmanaged<ChangeSink>.fromOpaque(context).takeUnretainedValue()
    let strings = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
    for index in 0..<count {
        let path = String(cString: strings[index])
        // Streams are already scoped to one root. APFS firmlinks and
        // mount points can prepend a physical volume path to that root.
        let dropped = flags[index] & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0
        if !dropped {
            guard let root = path.range(of: sink.prefix),
                  ProjectEvents.shouldWatch(String(path[root.upperBound...])) else { continue }
        }
        Task { @MainActor in sink.changed() }
        break
    }
}

final class ProjectEvents {
    private let stream: FSEventStreamRef
    init(root: URL, changed: @escaping @MainActor @Sendable () -> Void) throws {
        let sink = ChangeSink(root, changed: changed)
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(sink).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                _ = Unmanaged<ChangeSink>.fromOpaque(pointer).retain()
                return pointer
            },
            release: { pointer in
                if let pointer { Unmanaged<ChangeSink>.fromOpaque(pointer).release() }
            }, copyDescription: nil
        )
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagIgnoreSelf)
        let created = withExtendedLifetime(sink) {
            FSEventStreamCreate(nil, handleFiles, &context, [root.path] as CFArray,
                                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1, flags)
        }
        guard let created else { throw AgentError.watch }
        FSEventStreamSetDispatchQueue(created, .main)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            throw AgentError.watch
        }
        stream = created
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    static func shouldWatch(_ relativePath: String) -> Bool {
        let excluded: Set<Substring> = ["build", "node_modules", "target", "dist", "DerivedData", "__pycache__"]
        return !relativePath.isEmpty && !relativePath.split(separator: "/").contains {
            $0.hasPrefix(".") || excluded.contains($0)
        }
    }
}

final class SystemEvents {
    private let observers: [(NotificationCenter, any NSObjectProtocol)]
    @MainActor init(sleep: @escaping @MainActor @Sendable () -> Void,
                    wake: @escaping @MainActor @Sendable () -> Void,
                    clockChange: @escaping @MainActor @Sendable () -> Void) {
        let center = NSWorkspace.shared.notificationCenter
        observers = [
            (center, center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { sleep() }
            }),
            (center, center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { wake() }
            }),
            (.default, NotificationCenter.default.addObserver(forName: .NSSystemClockDidChange, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { clockChange() }
            })
        ]
    }
    deinit { for (center, observer) in observers { center.removeObserver(observer) } }
}
