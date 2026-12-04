import Foundation
#if os(Windows)
import WinSDK
#endif

/// The actions the pages can ask for, without a UI framework: the helper is a console program.
///
/// The Mac app opens a URL with `NSWorkspace` and shows a folder in Finder. Here the same three actions are done
/// with the tools the platform has, and each says plainly when it cannot.
public struct HelperActions: ActionHandler {
    public init() {}

    /// Opens the desktop conversation only when Windows has a Claude URL handler.
    public func open(hostSessionId: String) -> Bool {
        var parts = URLComponents()
        parts.scheme = "claude"
        parts.host = "code"
        parts.path = "/continue"
        parts.queryItems = [URLQueryItem(name: "session", value: hostSessionId),
                            URLQueryItem(name: "source", value: "desktop_action")]
        guard let url = parts.url else { return false }
        #if os(Windows)
        return hasHandler(for: "claude") && shellOpen(file: url.absoluteString)
        #else
        return (try? Subprocess.run(URL(filePath: "/usr/bin/open"), [url.absoluteString], timeout: 5))?.status == 0
        #endif
    }

    public func openInBrowser(_ url: URL) -> Bool {
        #if os(Windows)
        return shellOpen(file: url.absoluteString)
        #else
        return (try? Subprocess.run(URL(filePath: "/usr/bin/open"), [url.absoluteString], timeout: 5))?.status == 0
        #endif
    }

    /// Shows a folder in Explorer, or in the Finder.
    public func reveal(folder: URL) -> Bool {
        #if os(Windows)
        // ShellExecuteW, because Explorer wants `/select,"<path>"` with its own quoting.
        return shellOpen(file: "explorer.exe", parameters: "/select,\"\(folder.path)\"")
        #else
        return (try? Subprocess.run(URL(filePath: "/usr/bin/open"), ["-R", folder.path], timeout: 5)) != nil
        #endif
    }

    public func openAntigravity(sessionId: String, cwd: String?) async -> (ok: Bool, message: String) {
        #if os(Windows)
        let paths = HivePaths.current
        let table = (try? ProcessSources.system().snapshot()) ?? [:]
        guard let hub = AntigravityReader.hub(paths: paths, pidAlive: SessionReader.pidAlive, table: table) else {
            return (false, "Antigravityâ€™s local session server is unavailable.")
        }
        if (try? await AntigravityOpener(paths: paths).switchConversation(sessionId, hub: hub)) == true {
            if let app = table.values.first(where: { AgentProcesses.isAntigravityApp($0.cmd) }),
               let window = Self.mainWindow(of: DWORD(app.pid)) {
                _ = Self.bringForward(window)
            }
            return (true, "Opened session in Antigravity.")
        }
        return (false, "Antigravity’s desktop connection is unavailable.")
        #else
        return await AntigravityOpener(paths: .current).open(sessionId: sessionId, cwd: cwd)
        #endif
    }

    #if os(Windows)
    public var canOpenBrowserTranscript: Bool { true }

    public func openBrowserTranscript(_ html: String) -> Bool {
        let file = FileManager.default.temporaryDirectory.appending(path: "agent-hive-\(UUID().uuidString).html")
        do {
            try html.write(to: file, atomically: true, encoding: .utf8)
        } catch {
            return false
        }
        if shellOpen(file: file.path) { return true }
        try? FileManager.default.removeItem(at: file)
        return false
    }

    public var canResumeInTerminal: Bool { true }
    public var canOpenClaudeDesktop: Bool { hasHandler(for: "claude") }

    /// Continue a known conversation using its provider's CLI.
    public func openInTerminal(sessionId: String, cwd: String?, provider: String? = nil) -> Bool {
        guard Patterns.isID(sessionId) else { return false }
        let tool: String
        switch provider {
        case nil: tool = "claude"
        case "hermes": tool = "hermes"
        default: return false
        }
        let manager = FileManager.default
        guard let executable = ToolLocator.find(tool, home: manager.homeDirectoryForCurrentUser,
                                                environment: ProcessInfo.processInfo.environment) else { return false }
        var isDirectory: ObjCBool = false
        let directory = cwd.flatMap { manager.fileExists(atPath: $0, isDirectory: &isDirectory) && isDirectory.boolValue ? $0 : nil }
            ?? manager.homeDirectoryForCurrentUser.path
        let resume = "--resume \(sessionId)"
        if executable.pathExtension.lowercased() == "exe",
           shellOpen(file: "wt.exe", parameters: "-d . \"\(executable.path)\" \(resume)", directory: directory) {
            return true
        }
        return shellOpen(file: executable.path, parameters: resume, directory: directory)
    }

    /// The window a process owns that a person would call its window: visible, and big enough not to be a
    /// tooltip or a hidden message-only window.
    static func mainWindow(of pid: DWORD) -> HWND? {
        let lookup = WindowLookup(pid: pid)
        let context = Unmanaged.passUnretained(lookup).toOpaque()
        _ = EnumWindows(enumWindows, LPARAM(Int(bitPattern: context)))
        return lookup.found
    }

    /// Puts a window in front. Windows only grants the foreground to the active process, so this tries the plain
    /// call, then attaching to the target's input queue; when both are refused it flashes the taskbar button,
    /// which is what the Mac design settled on as acceptable.
    static func bringForward(_ window: HWND) -> Bool {
        if IsIconic(window) { _ = ShowWindow(window, SW_RESTORE) }
        _ = SetForegroundWindow(window)
        if GetForegroundWindow() == window { return true }

        let owner = GetWindowThreadProcessId(window, nil)
        let current = GetCurrentThreadId()
        if owner != 0, owner != current, AttachThreadInput(current, owner, true) {
            _ = BringWindowToTop(window)
            _ = SetForegroundWindow(window)
            _ = AttachThreadInput(current, owner, false)
            if GetForegroundWindow() == window { return true }
        }
        // Pressing and releasing Alt unlocks the foreground lock Windows keeps for the active process; without
        // it SetForegroundWindow from a background helper is silently ignored.
        keybd_event(BYTE(VK_MENU), 0, 0, 0)
        _ = SetForegroundWindow(window)
        keybd_event(BYTE(VK_MENU), 0, DWORD(KEYEVENTF_KEYUP), 0)
        if GetForegroundWindow() == window { return true }

        SwitchToThisWindow(window, true)
        if GetForegroundWindow() == window { return true }

        var info = FLASHWINFO()
        info.cbSize = UINT(MemoryLayout<FLASHWINFO>.size)
        info.hwnd = window
        info.dwFlags = UINT(FLASHW_ALL) | UINT(FLASHW_TIMERNOFG)
        _ = FlashWindowEx(&info)
        return false
    }

    /// Store apps have an AppX protocol handler even when the shell lookup has no executable to return.
    private func hasHandler(for scheme: String) -> Bool {
        func association(_ kind: ASSOCSTR) -> String? {
            var size = DWORD(1024)
            var buffer = [WCHAR](repeating: 0, count: Int(size))
            return scheme.withCString(encodedAs: UTF16.self) { schemePointer in
                buffer.withUnsafeMutableBufferPointer { out in
                    let status = AssocQueryStringW(ASSOCF(0), kind, schemePointer, nil, out.baseAddress, &size)
                    guard status == S_OK, let result = out.baseAddress else { return nil }
                    return String(decodingCString: result, as: UTF16.self)
                }
            }
        }
        return association(ASSOCSTR_EXECUTABLE) != nil || association(ASSOCSTR_PROGID)?.hasPrefix("AppX") == true
    }

    /// `ShellExecuteW`, which needs its own quoting rules and reports success as a value above 32.
    private func shellOpen(file: String, parameters: String? = nil, directory: String? = nil) -> Bool {
        var opened = false
        /// `withCString(encodedAs:)` for a pointer that may be nil, which `ShellExecuteW`'s arguments allow.
        func withWide<T>(_ value: String?, _ body: (UnsafePointer<WCHAR>?) -> T) -> T {
            guard let value else { return body(nil) }
            return value.withCString(encodedAs: UTF16.self) { body($0) }
        }
        withWide(file) { filePointer in
            withWide(parameters) { parametersPointer in
                withWide(directory) { directoryPointer in
                    let result = ShellExecuteW(nil, nil, filePointer, parametersPointer, directoryPointer, SW_SHOWNORMAL)
                    opened = Int(bitPattern: result) > 32
                }
            }
        }
        return opened
    }
    #endif
}

#if os(Windows)
/// What the `EnumWindows` callback is looking for. A C callback cannot capture, so the state travels through
/// the `LPARAM` argument.
private final class WindowLookup {
    let pid: DWORD
    var found: HWND?

    init(pid: DWORD) {
        self.pid = pid
    }
}

/// Top-level enumeration: stop at the first visible, reasonably sized window owned by the process.
private let enumWindows: WNDENUMPROC = { window, parameter in
    guard let window, let raw = UnsafeMutableRawPointer(bitPattern: Int(parameter)) else { return true }
    let lookup = Unmanaged<WindowLookup>.fromOpaque(raw).takeUnretainedValue()
    var owner: DWORD = 0
    _ = GetWindowThreadProcessId(window, &owner)
    guard owner == lookup.pid, IsWindowVisible(window) else { return true }
    var frame = RECT()
    guard GetWindowRect(window, &frame) else { return true }
    guard frame.right - frame.left >= 300, frame.bottom - frame.top >= 200 else { return true }
    lookup.found = window
    return false
}
#endif
