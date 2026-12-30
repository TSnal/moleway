import AppKit
import MolewayCore

/// 执行隧道的「打开动作」（浏览器 URL / 终端命令）以及复制等界面辅助。
@MainActor
enum OpenActionHandler {
    static func perform(_ action: OpenAction) {
        switch action.kind {
        case .none:
            return
        case .url:
            let raw = action.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return }
            let normalized = raw.contains("://") ? raw : "http://\(raw)"
            if let url = URL(string: normalized) {
                NSWorkspace.shared.open(url)
            }
        case .terminal:
            let command = action.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !command.isEmpty else { return }
            runInTerminal(command)
        }
    }

    /// 用 Terminal 执行命令：通过 AppleScript 传递字符串，避免 shell 拼接应用参数。
    private static func runInTerminal(_ command: String) {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let scriptSource = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        if let script = NSAppleScript(source: scriptSource) {
            var error: NSDictionary?
            script.executeAndReturnError(&error)
        }
    }

    static func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    static func openURL(_ url: URL) {
        NSWorkspace.shared.open(url)
    }
}
