import AppKit
import ScreenCaptureKit

struct ScreenShot {
    let image: LLMImage
    /// What was captured, shown to the user: "Google Chrome · Discord".
    let label: String
    let pixelSize: CGSize
}

enum ScreenError: LocalizedError {
    case permission, noWindow, failed(String)

    var errorDescription: String? {
        switch self {
        case .permission:
            return "读屏需要「屏幕录制」权限：在系统设置里打开 ChatPal 的开关，然后退出并重新打开浮窗"
        case .noWindow:
            return "没找到可以读的窗口，先点一下聊天窗口再试"
        case .failed(let why):
            return "截取窗口失败：\(why)"
        }
    }
}

/// Captures one window — the chat app the user is in — and nothing else on screen.
enum ScreenReader {
    static func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// `appName` picks a specific app's window instead of the frontmost app's (used by the self-test).
    static func captureChatWindow(appName: String? = nil) async throws -> ScreenShot {
        guard CGPreflightScreenCaptureAccess() else {
            // Shows the system prompt the first time and adds ChatPal to the list in System Settings.
            CGRequestScreenCaptureAccess()
            throw ScreenError.permission
        }

        // This app never becomes frontmost, so the frontmost app is the one the user is chatting in.
        // The window list comes front to back; take that app's topmost normal window.
        let me = ProcessInfo.processInfo.processIdentifier
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let candidates = list.filter { w in
            let bounds = w[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
            return (w[kCGWindowLayer as String] as? Int) == 0
                && (w[kCGWindowOwnerPID as String] as? pid_t) != me
                && (bounds["Width"] ?? 0) >= 300 && (bounds["Height"] ?? 0) >= 200
        }
        let pick: [String: Any]?
        if let appName {
            pick = candidates.first { ($0[kCGWindowOwnerName as String] as? String)?.localizedCaseInsensitiveContains(appName) == true }
        } else {
            pick = candidates.first { ($0[kCGWindowOwnerPID as String] as? pid_t) == frontPID } ?? candidates.first
        }
        guard let id = pick?[kCGWindowNumber as String] as? CGWindowID else { throw ScreenError.noWindow }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.windowID == id }) else { throw ScreenError.noWindow }

            // Capturing by window keeps other windows out of the picture, this panel included.
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let scale = CGFloat(filter.pointPixelScale)
            var width = window.frame.width * scale, height = window.frame.height * scale
            // Enough resolution to read chat text; more only costs time.
            let longest = max(width, height)
            if longest > 2000 {
                width *= 2000 / longest
                height *= 2000 / longest
            }
            let config = SCStreamConfiguration()
            config.width = max(1, Int(width))
            config.height = max(1, Int(height))
            config.showsCursor = false

            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            guard let jpeg = NSBitmapImageRep(cgImage: cgImage)
                .representation(using: .jpeg, properties: [.compressionFactor: 0.82]) else {
                throw ScreenError.failed("图片编码失败")
            }
            let app = window.owningApplication?.applicationName ?? ""
            let title = (window.title ?? "").trimmingCharacters(in: .whitespaces)
            let label = [app, String(title.prefix(40))].filter { !$0.isEmpty }.joined(separator: " · ")
            return ScreenShot(image: LLMImage(data: jpeg, mediaType: "image/jpeg"), label: label.isEmpty ? "当前窗口" : label,
                              pixelSize: CGSize(width: cgImage.width, height: cgImage.height))
        } catch let error as ScreenError {
            throw error
        } catch {
            throw ScreenError.failed(error.localizedDescription)
        }
    }
}

/// Puts text into the chat app's input box by pasting, the one way that works in every
/// app including web-based ones. It only fills: sending stays the user's own keystroke.
enum ChatInput {
    /// Posting keystrokes to another app needs the Accessibility permission.
    static var allowed: Bool { CGPreflightPostEventAccess() }

    /// Shows the system prompt the first time and lists ChatPal under Accessibility.
    static func requestAccess() { CGRequestPostEventAccess() }

    static func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Sends ⌘V to whatever has keyboard focus. The text must already be on the clipboard.
    static func paste() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let v = CGKeyCode(9) // the V key
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: down)
            event?.flags = .maskCommand
            event?.post(tap: .cgSessionEventTap)
        }
    }
}
