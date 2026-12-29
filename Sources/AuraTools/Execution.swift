import AppKit
import AudioToolbox
import Darwin
import EventKit
import IOKit.ps

/// A system permission sheet can outlive its caller. Resolve the caller once and
/// cancel the worker, which checks cancellation before committing any later change.
@MainActor private final class PendingAction {
    var continuation: CheckedContinuation<String, any Error>?
    var worker: Task<Void, Never>?
    var timer: Task<Void, Never>?

    func finish(_ result: Result<String, any Error>) {
        guard let continuation else { return }
        self.continuation = nil
        worker?.cancel()
        timer?.cancel()
        worker = nil
        timer = nil
        continuation.resume(with: result)
    }
}

extension ToolKit {
    @MainActor static func timed(seconds: Double, action: @escaping @MainActor @Sendable () async throws -> String) async throws -> String {
        let pending = PendingAction()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pending.continuation = continuation
                pending.worker = Task {
                    do {
                        try Task.checkCancellation()
                        pending.finish(.success(try await action()))
                    } catch { pending.finish(.failure(error)) }
                }
                pending.timer = Task {
                    do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                    pending.finish(.failure(ToolError("Время ожидания истекло. Проверьте результат перед повтором.")))
                }
            }
        } onCancel: {
            Task { @MainActor in pending.finish(.failure(CancellationError())) }
        }
    }

    @MainActor static func execute(_ request: ToolRequest, folder: URL?, targetPID: Int32?) async throws -> String {
        try Task.checkCancellation()
        let argument = request.argument
        switch request.info.operation {
        case .time: return Date.now.formatted(date: .complete, time: .standard)
        case .system: return systemReport()
        case .storage: return try storageReport()
        case .power: return powerReport()
        case .volumeStatus: return try volumeReport()
        case .app:
            let url = try await application(named: argument)
            try Task.checkCancellation()
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
            return "Открыто приложение «\(url.deletingPathExtension().lastPathComponent)»."
        case .website:
            guard let url = request.webURL, NSWorkspace.shared.open(url) else { throw ToolError("Не удалось открыть адрес.") }
            return "Адрес передан браузеру."
        case .processes:
            let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
            let entries: [(String, UInt64)] = apps.compactMap { app in
                var task = proc_taskinfo()
                let size = Int32(MemoryLayout.size(ofValue: task))
                guard proc_pidinfo(app.processIdentifier, PROC_PIDTASKINFO, 0, &task, size) == size,
                      let name = app.localizedName else { return nil }
                return (name, task.pti_resident_size)
            }
            guard !entries.isEmpty else { throw ToolError("Нет доступных данных о процессах.") }
            return entries.sorted { $0.1 > $1.1 }.prefix(10).map { "\($0.0)  ·  \($0.1 / 1_048_576) МиБ" }.joined(separator: "\n")
        case .active, .minimize, .zoom, .windowCenter, .windowLeft, .windowRight, .windowFill, .selection, .ocr, .tree, .translate, .explain, .describe, .code:
            guard let pid = targetPID, pid != getpid(),
                  let app = NSRunningApplication(processIdentifier: pid),
                  !app.isTerminated, let bundleID = app.bundleIdentifier else {
                throw ToolError("Откройте панель из нужного приложения и повторите запрос.")
            }
            if request.info.operation == .active { return app.localizedName ?? bundleID }
            return try await ContextTools.run(request.info.operation, pid: pid, bundleID: bundleID)
        case .clipboard:
            let board = NSPasteboard.general
            let types = board.types?.map { $0.rawValue.lowercased() } ?? []
            guard !types.contains(where: { tag in ["concealed", "transient", "password"].contains(where: tag.contains) }),
                  let value = board.string(forType: .string) else { throw ToolError("Нет доступного открытого текста.") }
            return try ToolRequest.protect(value)
        case .copy:
            let board = NSPasteboard.general
            board.prepareForNewContents(with: .currentHostOnly)
            guard board.setString(argument, forType: .string) else { throw ToolError("Ошибка записи в буфер обмена.") }
            return "Текст скопирован на этом Mac."
        case .reminder, .datedReminder, .event: return try await addToCalendar(request)
        case .volume: return try await setVolume(argument)
        case .pause, .play, .next, .shortcut, .diagnostic: return try await runProcess(request)
        case .find, .list, .read, .create, .append, .move, .rename, .mkdir:
            guard let folder else { throw ToolError("Выберите папку.") }
            return try await fileOperation(request, folder)
        }
    }

    private static func systemReport() -> String {
        let system = ProcessInfo.processInfo
        var load = [Double](repeating: 0, count: 3)
        let average = getloadavg(&load, 3) == 3 ? load.map { String(format: "%.2f", $0) }.joined(separator: " · ") : "—"
        var processor = [CChar](repeating: 0, count: 128)
        var count = processor.count
        let chip: String
        if sysctlbyname("machdep.cpu.brand_string", &processor, &count, nil, 0) == 0 {
            chip = String(decoding: processor.prefix(max(0, count - 1)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        } else { chip = "Mac" }
        return """
        macOS · \(system.operatingSystemVersionString)
        \(chip) · \(system.processorCount) ядер · \(system.physicalMemory / 1_073_741_824) ГиБ
        Средняя нагрузка за 1, 5 и 15 мин · \(average)
        """
    }

    private static func storageReport() throws -> String {
        // Home is normally on the writable APFS data volume (rather than sealed system volume).
        let root = FileManager.default.homeDirectoryForCurrentUser
        let values = try root.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey])
        guard let total = values.volumeTotalCapacity, let free = values.volumeAvailableCapacity, total > 0, free >= 0 else {
            throw ToolError("Сведения о свободном месте недоступны.")
        }
        let gib = 1_073_741_824.0
        return String(format: "Том пользователя · %.1f ГиБ всего · %.1f ГиБ свободно", Double(total) / gib, Double(free) / gib)
    }

    private static func powerReport() -> String {
        var lines: [String] = []
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() {
            if let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
                for source in sources {
                    guard let details = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                          details[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
                    if let current = details[kIOPSCurrentCapacityKey] as? Int,
                       let maximum = details[kIOPSMaxCapacityKey] as? Int, maximum > 0, current >= 0 {
                        let percent = Int((Double(current) / Double(maximum) * 100).rounded())
                        lines.append("Батарея · \(min(100, max(0, percent)))%")
                    }
                    if details[kIOPSIsChargingKey] as? Bool == true { lines.append("Идёт зарядка") }
                    break
                }
            }
            if let supply = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() {
                let description = supply as String
                if description == kIOPSACPowerValue { lines.append("Питание от сети") }
                else if description == kIOPSBatteryPowerValue { lines.append("Питание от батареи") }
                else { lines.append("Источник питания: другой") }
            }
        }
        if lines.isEmpty { lines.append("Сведения об источнике питания недоступны.") }
        lines.append("Энергосбережение · " + (ProcessInfo.processInfo.isLowPowerModeEnabled ? "включено" : "выключено"))
        return lines.joined(separator: "\n")
    }

    @concurrent private static func fileOperation(_ request: ToolRequest, _ folder: URL) async throws -> String {
        try FileTools.run(request, folder: folder)
    }

    @concurrent private static func application(named name: String) async throws -> URL {
        let aliases = ["калькулятор": "Calculator", "заметки": "Notes", "музыка": "Music", "календарь": "Calendar",
                       "напоминания": "Reminders", "просмотр": "Preview", "терминал": "Terminal", "сафари": "Safari"]
        let key = aliases[name.lowercased()] ?? name
        let search = ["/System/Applications", "/System/Applications/Utilities", "/Applications", "/Applications/Utilities"]
        for directory in search {
            let root = URL(fileURLWithPath: directory, isDirectory: true)
            let entries = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? []
            for url in entries where url.pathExtension == "app" {
                try Task.checkCancellation()
                let stem = url.deletingPathExtension().lastPathComponent
                if (stem.caseInsensitiveCompare(key) == .orderedSame || url.lastPathComponent.caseInsensitiveCompare(key) == .orderedSame),
                   try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false {
                    return url
                }
            }
        }
        throw ToolError("Приложение по этому имени не найдено в папке программ.")
    }

    @concurrent private static func addToCalendar(_ request: ToolRequest) async throws -> String {
        let store = EKEventStore()
        if request.info.operation == .event {
            guard let start = request.date, try await store.requestWriteOnlyAccessToEvents() else {
                throw ToolError("Нет разрешения на создание событий.")
            }
            let event = EKEvent(eventStore: store)
            event.calendar = store.defaultCalendarForNewEvents
            guard event.calendar != nil else { throw ToolError("Календарь по умолчанию недоступен.") }
            event.title = request.fields.1
            event.startDate = start
            event.endDate = start.addingTimeInterval(3600)
            try Task.checkCancellation()
            try store.save(event, span: .thisEvent)
            return "Событие добавлено на \(start.formatted())."
        }
        guard try await store.requestFullAccessToReminders(),
              let calendar = store.defaultCalendarForNewReminders() else {
            throw ToolError("Нет доступа к списку напоминаний по умолчанию.")
        }
        let reminder = EKReminder(eventStore: store)
        reminder.calendar = calendar
        if request.info.operation == .datedReminder {
            // Recheck after the system permission prompt; the due time may have elapsed.
            guard let due = request.date, due > .now else { throw ToolError("Время напоминания уже прошло.") }
            reminder.title = request.fields.1
            var components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: due)
            components.calendar = Calendar.current
            components.timeZone = .current
            reminder.dueDateComponents = components
            reminder.addAlarm(EKAlarm(absoluteDate: due))
        } else {
            reminder.title = request.argument
        }
        try Task.checkCancellation()
        try store.save(reminder, commit: true)
        if let due = request.info.operation == .datedReminder ? request.date : nil {
            return "Напоминание добавлено на \(due.formatted())."
        }
        return "Напоминание добавлено без срока."
    }

    private static func defaultAudioDevice() throws -> AudioDeviceID {
        var output = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var length = UInt32(MemoryLayout.size(ofValue: id))
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &output, 0, nil, &length, &id) == noErr,
              id != AudioDeviceID(kAudioObjectUnknown) else {
            throw ToolError("Нет доступного устройства вывода.")
        }
        return id
    }

    private static func volumeReport() throws -> String {
        let id = try defaultAudioDevice()
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var volume: Float32 = 0
        var length = UInt32(MemoryLayout.size(ofValue: volume))
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &length, &volume) == noErr,
              volume.isFinite, (0...1).contains(volume) else {
            throw ToolError("Устройство не сообщает текущую громкость.")
        }
        return "Громкость · \(Int((volume * 100).rounded()))%"
    }

    @concurrent private static func setVolume(_ argument: String) async throws -> String {
        guard let percent = Float(argument), (0...100).contains(percent) else {
            throw ToolError("Укажите громкость от 0 до 100%.")
        }
        let id = try defaultAudioDevice()
        var volume = percent / 100
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        try Task.checkCancellation()
        guard AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout.size(ofValue: volume)), &volume) == noErr else {
            throw ToolError("Устройство не поддерживает изменение громкости.")
        }
        return "Громкость установлена на \(argument)%."
    }

    @concurrent private static func runProcess(_ request: ToolRequest) async throws -> String {
        let process = Process()
        let output = Pipe()
        switch request.info.operation {
        case .diagnostic:
            guard let command = ToolRequest.diagnostics[request.argument] else { throw ToolError("Команда запрещена.") }
            process.executableURL = URL(fileURLWithPath: command[0])
            process.arguments = Array(command.dropFirst())
            process.standardOutput = output
        case .shortcut:
            process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            process.arguments = ["run", request.argument]
            process.standardOutput = FileHandle.nullDevice
        case .play, .pause, .next:
            let command = switch request.info.operation {
            case .play: "play"
            case .pause: "pause"
            default: "next track"
            }
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", "tell application id \"com.apple.Music\" to \(command)"]
            process.standardOutput = FileHandle.nullDevice
        default: throw ToolError("Внешнее действие запрещено.")
        }
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        while process.isRunning { try await Task.sleep(for: .milliseconds(100)) }
        guard process.terminationStatus == 0 else { throw ToolError("Команда завершилась с ошибкой. Проверьте название и разрешения автоматизации macOS.") }
        guard request.info.operation == .diagnostic else { return "Команда выполнена." }
        let data = try output.fileHandleForReading.read(upToCount: 4096) ?? Data()
        return try ToolRequest.protect(String(decoding: data, as: UTF8.self))
    }
}
