import Foundation
#if canImport(FoundationNetworking)
// On Windows, URLSession and friends live in a separate module.
import FoundationNetworking
#endif

/// Runs `open` and `osascript` for the Antigravity action.
public protocol AppLauncher: Sendable {
    func run(_ program: String, _ arguments: [String])
}

/// The two things the Antigravity action asks of the window's Chrome DevTools endpoint on 127.0.0.1.
public protocol DevToolsClient: Sendable {
    /// One GET (`/json/list`, `/json/activate/<id>`), with a two-second limit.
    func get(_ url: URL) async throws -> Data
    /// Sends `Page.navigate` to `url` over the page's DevTools WebSocket and waits up to two seconds for the answer.
    func navigate(webSocket: URL, to url: String) async throws
}

/// "Open in Antigravity": brings the Antigravity window forward and switches it to the conversation through
/// the Chrome DevTools Protocol, as server.py's `open_antigravity_session` does. It reads only the DevTools port
/// file, the page list and the daemon file's port.
public struct AntigravityOpener: Sendable {
    let paths: HivePaths
    let launcher: AppLauncher
    let devtools: DevToolsClient
    let pidAlive: @Sendable (Int32) -> Bool
    let pause: @Sendable (Double) async -> Void
    let processes: @Sendable () -> [Int32: ProcRecord]

    public init(paths: HivePaths, launcher: AppLauncher = ProcessLauncher(), devtools: DevToolsClient = URLSessionDevTools(),
                pidAlive: @escaping @Sendable (Int32) -> Bool = SessionReader.pidAlive,
                pause: @escaping @Sendable (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
                processes: @escaping @Sendable () -> [Int32: ProcRecord] = { (try? ProcessSources.system().snapshot()) ?? [:] }) {
        self.paths = paths
        self.launcher = launcher
        self.devtools = devtools
        self.pidAlive = pidAlive
        self.pause = pause
        self.processes = processes
    }

    /// The program that shows the Antigravity window: `open -a` on the Mac, the app itself on Windows, where a
    /// second launch lands in the running instance and brings its window forward. Static so a test can say what
    /// to expect on either system without building an opener.
    public static func launchCommand(paths: HivePaths) -> (program: String, arguments: [String]) {
        #if os(Windows)
        return (paths.antigravityApp.appending(path: "Antigravity.exe").path, [])
        #else
        return ("/usr/bin/open", ["-a", "Antigravity"])
        #endif
    }

    var launchCommand: (program: String, arguments: [String]) { Self.launchCommand(paths: paths) }

    private func bringForward() { let command = launchCommand; launcher.run(command.program, command.arguments) }

    private func portFile() -> URL? {
        paths.antigravityDevToolsPorts.first {
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: $0.path, isDirectory: &isDir) && !isDir.boolValue
        }
    }

    struct Failure: Error, CustomStringConvertible { var description: String }
    struct MissingAddress: Error {}

    public func open(sessionId sid: String, cwd: String?) async -> (ok: Bool, message: String) {
        var file = portFile()
        if file == nil {
            bringForward()
            for _ in 0..<8 {
                await pause(0.25)
                file = portFile()
                if file != nil { break }
            }
        }
        guard let file else {
            var isDir: ObjCBool = false
            if let cwd, !cwd.isEmpty, FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue {
                let command = launchCommand
                launcher.run(command.program, command.arguments + [cwd])
            } else {
                bringForward()
            }
            return (true, "Launched Antigravity.")
        }
        do {
            guard try await switchConversation(sid, portFile: file) else {
                bringForward()
                return (true, "Brought Antigravity to front.")
            }
            bringForward()
            #if os(macOS)
            launcher.run("/usr/bin/osascript", ["-e", "tell application \"Antigravity\" to activate"])
            #endif
            return (true, "Opened session in Antigravity.")
        } catch {
            bringForward()
            if error is MissingAddress {
                return (false, "Brought Antigravity forward, but couldn't find the session's address.")
            }
            let reason = (error as? Failure)?.description ?? error.localizedDescription
            return (false, "Brought Antigravity forward, but couldn't switch to the session: \(reason)")
        }
    }

    /// Switches an already available Antigravity window. Windows can then use the same conversation's
    /// browser URL when the app was started without its optional DevTools endpoint.
    func switchConversation(_ sid: String, hub: AntigravityHub) async throws -> Bool {
        guard let file = portFile() else { return false }
        let ports = Set([hub.httpPort.int, hub.httpsPort.int].compactMap { $0 })
        return try await switchConversation(sid, portFile: file, hubPorts: ports)
    }

    private func switchConversation(_ sid: String, portFile: URL, hubPorts: Set<Int>? = nil) async throws -> Bool {
        guard Patterns.isID(sid) else { return false }
        let first = (try String(contentsOf: portFile, encoding: .utf8)).components(separatedBy: "\n").first ?? ""
        guard let port = Int(Text.strip(first)), (1...65_535).contains(port) else {
            throw Failure(description: "Invalid Antigravity DevTools port.")
        }
        let root = "http://127.0.0.1:\(port)"
        let targets = try JSON.parse(try await devtools.get(URL(string: root + "/json/list")!))
        let pages = (targets.array ?? []).filter { page in
            guard page["type"]?.string == "page", let current = page["url"]?.string else { return false }
            guard let hubPorts else { return current.contains("127.0.0.1") }
            guard let url = URL(string: current), url.host == "127.0.0.1", let port = url.port else { return false }
            return hubPorts.contains(port) && (url.scheme == "http" || url.scheme == "https")
        }
        let conversationPath = "/c/\(sid)"
        func isSelected(_ page: JSON) -> Bool {
            (page["url"]?.string).flatMap { URL(string: $0)?.path } == conversationPath
        }
        guard let page = pages.first(where: isSelected) ?? pages.first,
              let pageID = page["id"]?.string,
              pageID.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
              let activate = URL(string: root + "/json/activate/" + pageID) else { return false }
        if hubPorts == nil { _ = try? await devtools.get(activate) }
        if !isSelected(page) {
            guard let socket = page["webSocketDebuggerUrl"]?.string, let ws = URL(string: socket),
                  ws.scheme == "ws", ws.host == "127.0.0.1", ws.port == port else { return false }
            let current = page["url"]?.string ?? ""
            var components = URLComponents(string: current)
            if components?.host != "127.0.0.1" {
                guard let hub = AntigravityReader.hub(paths: paths, pidAlive: pidAlive, table: processes()),
                      let hubPort = hub.httpsPort.int, (1...65_535).contains(hubPort) else {
                    throw MissingAddress()
                }
                components = URLComponents(string: "https://127.0.0.1:\(hubPort)")
            }
            if let path = components?.path, let route = path.range(of: "/c/") {
                components?.path = String(path[..<route.lowerBound]) + conversationPath
            } else {
                let prefix = components?.path ?? ""
                components?.path = (prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix) + conversationPath
            }
            components?.query = nil
            components?.fragment = nil
            guard let destination = components?.url else { return false }
            try await devtools.navigate(webSocket: ws, to: destination.absoluteString)
        }
        if hubPorts != nil { _ = try await devtools.get(activate) }
        return true
    }
}

/// Runs a program with a five-second limit, as server.py's `subprocess.run(..., timeout=5)`.
public struct ProcessLauncher: AppLauncher {
    public init() {}

    public func run(_ program: String, _ arguments: [String]) {
        _ = try? Subprocess.run(URL(filePath: program), arguments, timeout: 5)
    }
}

/// The DevTools endpoint over URLSession, with no cache, cookies or proxies.
public struct URLSessionDevTools: DevToolsClient {
    nonisolated(unsafe) static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config)
    }()

    public init() {}

    public func get(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        let (data, response) = try await Self.session.data(for: request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    public func navigate(webSocket: URL, to url: String) async throws {
        let task = Self.session.webSocketTask(with: webSocket)
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }
        let message: JSON = ["id": 1, "method": "Page.navigate", "params": ["url": .string(url)]]
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await task.send(.string(String(decoding: message.serialized(), as: UTF8.self)))
                while true {
                    let reply = try await task.receive()
                    guard case let .string(text) = reply else { continue }
                    let response = try JSON.parse(text)
                    guard response["id"]?.int == 1 else { continue }
                    guard response["error"] == nil, let result = response["result"], result["errorText"] == nil else {
                        throw URLError(.badServerResponse)
                    }
                    return
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(2))
                throw URLError(.timedOut)
            }
            defer {
                task.cancel(with: .normalClosure, reason: nil)
                group.cancelAll()
            }
            try await group.next()
        }
    }
}
