import ApplicationServices
import Foundation
import ScreenCaptureKit
import Vision

/// Restrict reads to known document apps. Browsers do not expose a reliable
/// cross-browser private-window flag, so no browser is eligible.
enum ContextTools {
    private static let documentApps: Set<String> = [
        "com.apple.TextEdit", "com.apple.Preview", "com.apple.dt.Xcode", "com.microsoft.VSCode",
        "com.apple.iWork.Pages", "com.apple.iWork.Numbers", "com.apple.iWork.Keynote",
        "com.apple.Notes", "com.apple.finder", "com.apple.Dictionary"
    ]

    static func permitted(bundleID: String, title: String) -> Bool {
        guard documentApps.contains(bundleID), !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let excluded = ["private", "приват", "incognito", "инкогнито", "password", "парол", "keychain",
                        "ключей", "secret", "секрет", "credential", ".env", "id_rsa", ".pem", "token"]
        return !excluded.contains(where: title.localizedCaseInsensitiveContains)
    }

    @concurrent static func run(_ operation: Operation, pid: pid_t, bundleID: String) async throws -> String {
        guard documentApps.contains(bundleID) else {
            throw ToolError("Поддерживаются только разрешённые приложения для документов. Браузеры и менеджеры паролей исключены.")
        }
        try Task.checkCancellation()
        if [.ocr, .explain, .describe].contains(operation) { return try await capture(pid: pid, bundleID: bundleID) }
        return try await accessibility(operation, pid: pid, bundleID: bundleID)
    }

    private static func capture(pid: pid_t, bundleID: String) async throws -> String {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            throw ToolPermissionIssue.screenRecording
        }
        try Task.checkCancellation()
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let candidates = content.windows.filter {
            $0.owningApplication?.processID == pid && $0.owningApplication?.bundleIdentifier == bundleID
            && $0.windowLayer == 0 && $0.isOnScreen
        }
        guard candidates.count == 1, let window = candidates.first,
              permitted(bundleID: bundleID, title: window.title ?? "") else {
            throw ToolError("Оставьте у приложения одно видимое окно с открытым документом без личных данных.")
        }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let frame = window.frame
        guard frame.width > 0 && frame.height > 0 else { throw ToolError("Окно недоступно.") }
        let scale = min(2, 2560 / max(frame.width, frame.height))
        config.width = max(1, Int(frame.width * scale))
        config.height = max(1, Int(frame.height * scale))
        config.showsCursor = false
        try Task.checkCancellation()
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return try recognize(image)
    }

    static func recognize(_ image: CGImage) throws -> String {
        try Task.checkCancellation()
        let recognition = VNRecognizeTextRequest()
        recognition.recognitionLevel = .accurate
        let languages = try recognition.supportedRecognitionLanguages()
        recognition.recognitionLanguages = ["ru-RU", "en-US"].filter(languages.contains)
        recognition.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: image).perform([recognition])
        try Task.checkCancellation()
        let text = recognition.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n") ?? ""
        return try ToolRequest.protect(text)
    }

    private static func attribute(_ item: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        AXUIElementSetMessagingTimeout(item, 0.25)
        guard AXUIElementCopyAttributeValue(item, key as CFString, &result) == .success else { return nil }
        return result
    }

    private static func element(_ item: AXUIElement, _ key: String, pid: pid_t) -> AXUIElement? {
        guard let value = attribute(item, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let child = value as! AXUIElement
        var owner: pid_t = 0
        guard AXUIElementGetPid(child, &owner) == .success, owner == pid else { return nil }
        return child
    }

    private static func accessibility(_ operation: Operation, pid: pid_t, bundleID: String) async throws -> String {
        guard AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) else {
            throw ToolPermissionIssue.accessibility
        }
        let app = AXUIElementCreateApplication(pid)
        guard let window = element(app, kAXFocusedWindowAttribute, pid: pid),
              let title = attribute(window, kAXTitleAttribute) as? String,
              permitted(bundleID: bundleID, title: title) else {
            throw ToolError("Окно недоступно или исключено из чтения.")
        }
        try Task.checkCancellation()
        switch operation {
        case .minimize:
            guard AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success else {
                throw ToolError("Это окно нельзя свернуть.")
            }
            return "Окно свёрнуто."
        case .zoom:
            guard let button = element(window, kAXZoomButtonAttribute, pid: pid),
                  (attribute(button, kAXEnabledAttribute) as? Bool) == true else {
                throw ToolError("Системная кнопка изменения размера недоступна.")
            }
            try Task.checkCancellation()
            guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
                throw ToolError("Не удалось изменить размер этого окна.")
            }
            return "Команда изменения размера передана окну."
        case .windowCenter, .windowLeft, .windowRight, .windowFill:
            let placement: WindowPlacement = switch operation {
            case .windowCenter: .center
            case .windowLeft: .left
            case .windowRight: .right
            default: .fill
            }
            return try await placeWindow(placement, app: app, window: window, pid: pid, bundleID: bundleID, originalTitle: title)
        case .selection, .translate, .code:
            guard let focused = element(app, kAXFocusedUIElementAttribute, pid: pid),
                  let parent = element(focused, kAXWindowAttribute, pid: pid), CFEqual(parent, window),
                  let role = attribute(focused, kAXRoleAttribute) as? String,
                  [kAXTextAreaRole, kAXTextFieldRole, kAXStaticTextRole].contains(role),
                  (attribute(focused, kAXSubroleAttribute) as? String) != kAXSecureTextFieldSubrole,
                  let text = attribute(focused, kAXSelectedTextAttribute) as? String else {
                throw ToolError("Нет доступного выделения. Выделите текст в редакторе до вызова Donet.")
            }
            return try ToolRequest.protect(text)
        case .tree:
            var result: [String] = []
            try describe(window, depth: 0, result: &result)
            return try ToolRequest.protect(result.joined(separator: "\n"))
        default: throw ToolError("Операция с окном недоступна.")
        }
    }

    private static func layoutFrame(_ window: AXUIElement) -> CGRect? {
        guard let rawOrigin = attribute(window, kAXPositionAttribute), CFGetTypeID(rawOrigin) == AXValueGetTypeID(),
              let rawSize = attribute(window, kAXSizeAttribute), CFGetTypeID(rawSize) == AXValueGetTypeID() else { return nil }
        let originValue = rawOrigin as! AXValue
        let sizeValue = rawSize as! AXValue
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetType(originValue) == .cgPoint, AXValueGetType(sizeValue) == .cgSize,
              AXValueGetValue(originValue, .cgPoint, &origin), AXValueGetValue(sizeValue, .cgSize, &size) else { return nil }
        let frame = CGRect(origin: origin, size: size)
        return WindowGeometry.valid(frame) ? frame : nil
    }

    private static func layoutSettable(_ window: AXUIElement, key: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(window, key as CFString, &settable) == .success && settable.boolValue
    }

    private static func layoutSetPosition(_ window: AXUIElement, position: CGPoint) throws {
        var position = position
        guard let value = AXValueCreate(.cgPoint, &position),
              AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value) == .success else {
            throw ToolError("Приложение не приняло положение окна. Если размер уже менялся, проверьте окно.")
        }
    }

    private static func layoutSetSize(_ window: AXUIElement, size: CGSize) throws {
        var size = size
        guard let value = AXValueCreate(.cgSize, &size),
              AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value) == .success else {
            throw ToolError("Приложение не приняло размер окна. Если положение уже менялось, проверьте окно.")
        }
    }

    private static func verifyLayoutWindow(app: AXUIElement, window: AXUIElement, pid: pid_t,
                                           bundleID: String, originalTitle: String) throws {
        try Task.checkCancellation()
        // No newly focused window is substituted midway through a multi-step move.
        guard let focused = element(app, kAXFocusedWindowAttribute, pid: pid), CFEqual(focused, window),
              let title = attribute(window, kAXTitleAttribute) as? String, title == originalTitle,
              permitted(bundleID: bundleID, title: title),
              (attribute(window, kAXRoleAttribute) as? String) == kAXWindowRole,
              (attribute(window, kAXSubroleAttribute) as? String) == kAXStandardWindowSubrole,
              (attribute(window, kAXModalAttribute) as? Bool) != true,
              (attribute(window, kAXMinimizedAttribute) as? Bool) != true,
              (attribute(window, "AXFullScreen") as? Bool) != true else {
            throw ToolError("Обычное окно приложения стало недоступно или изменилось. Проверьте его перед повтором.")
        }
    }

    private static func waitForLayoutFrame(window: AXUIElement, position: CGPoint? = nil, size: CGSize? = nil) async throws -> CGRect {
        // Some apps update accessibility geometry asynchronously. Poll only
        // this same window, and never report success from an AX write code alone.
        for attempt in 0..<5 {
            try Task.checkCancellation()
            if let frame = layoutFrame(window),
               (position.map { WindowGeometry.samePosition(frame.origin, $0) } ?? true),
               (size.map { WindowGeometry.sameSize(frame.size, $0) } ?? true) { return frame }
            if attempt < 4 { try await Task.sleep(for: .milliseconds(70)) }
        }
        throw ToolError("Приложение не подтвердило запрошенную геометрию. Окно могло измениться частично; проверьте его.")
    }

    private static func placeWindow(_ placement: WindowPlacement, app: AXUIElement, window: AXUIElement, pid: pid_t,
                                    bundleID: String, originalTitle: String) async throws -> String {
        try verifyLayoutWindow(app: app, window: window, pid: pid, bundleID: bundleID, originalTitle: originalTitle)
        guard let original = layoutFrame(window) else { throw ToolError("Размер или положение окна недоступны.") }
        let displays = await WindowGeometry.screenSnapshot()
        guard let target = WindowGeometry.target(for: original, on: displays, placement: placement) else {
            throw ToolError("Не удалось однозначно определить экран окна. Переместите его на нужный экран и повторите запрос.")
        }
        let move = !WindowGeometry.samePosition(original.origin, target.origin)
        let resize = !WindowGeometry.sameSize(original.size, target.size)
        guard move || resize else { return "Окно уже находится в выбранной области." }
        guard layoutSettable(window, key: kAXPositionAttribute),
              !resize || layoutSettable(window, key: kAXSizeAttribute) else {
            throw ToolError("Это окно не разрешает нужное изменение положения или размера.")
        }

        // A display can be connected/disconnected or a work area can change while
        // an application animates. Stop rather than use a stale screen snapshot.
        func verifyBeforeStep(expected: CGRect) async throws {
            try Task.checkCancellation()
            guard await WindowGeometry.screenSnapshot() == displays else {
                throw ToolError("Рабочая область экрана изменилась. Проверьте положение окна и повторите запрос.")
            }
            try verifyLayoutWindow(app: app, window: window, pid: pid, bundleID: bundleID, originalTitle: originalTitle)
            guard let actual = layoutFrame(window), WindowGeometry.samePosition(actual.origin, expected.origin),
                  WindowGeometry.sameSize(actual.size, expected.size) else {
                throw ToolError("Геометрия окна изменилась во время команды. Проверьте окно перед повтором.")
            }
        }

        var current = original
        // Shrink before moving, grow after moving: a large window is not
        // deliberately positioned across neighbouring displays on its way to a tile.
        let intermediate = WindowGeometry.shrinkFirst(from: current.size, to: target.size)
        if !WindowGeometry.sameSize(current.size, intermediate) {
            try await verifyBeforeStep(expected: current)
            try layoutSetSize(window, size: intermediate)
            current = try await waitForLayoutFrame(window: window, size: intermediate)
        }
        if !WindowGeometry.samePosition(current.origin, target.origin) {
            try await verifyBeforeStep(expected: current)
            try layoutSetPosition(window, position: target.origin)
            current = try await waitForLayoutFrame(window: window, position: target.origin, size: intermediate)
        }
        if !WindowGeometry.sameSize(current.size, target.size) {
            try await verifyBeforeStep(expected: current)
            try layoutSetSize(window, size: target.size)
            current = try await waitForLayoutFrame(window: window, size: target.size)
        }
        // Some apps move the top-left corner when changing size. At most one
        // final correction to the requested position, after rechecking the same window.
        if !WindowGeometry.samePosition(current.origin, target.origin) {
            try await verifyBeforeStep(expected: current)
            try layoutSetPosition(window, position: target.origin)
        }
        current = try await waitForLayoutFrame(window: window, position: target.origin, size: target.size)
        try await verifyBeforeStep(expected: current)

        return switch placement {
        case .center: "Окно размещено по центру рабочей области экрана."
        case .left: "Окно занимает левую половину рабочей области экрана."
        case .right: "Окно занимает правую половину рабочей области экрана."
        case .fill: "Окно занимает всю рабочую область экрана."
        }
    }

    private static func describe(_ item: AXUIElement, depth: Int, result: inout [String]) throws {
        try Task.checkCancellation()
        guard let role = attribute(item, kAXRoleAttribute) as? String else { return }
        result.append(String(repeating: "  ", count: depth) + String(role.prefix(64)))
        guard depth < 4, result.count < 48 else { return }
        var raw: CFArray?
        guard AXUIElementCopyAttributeValues(item, kAXChildrenAttribute as CFString, 0, 12, &raw) == .success,
              let children = raw as? [AXUIElement] else { return }
        for child in children {
            guard result.count < 48 else { return }
            try describe(child, depth: depth + 1, result: &result)
        }
    }
}
