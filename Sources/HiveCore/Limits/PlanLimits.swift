import Foundation

/// The `/api/limits` card shape: `{id, title, kind, state, windows?, balance?, spent?, updatedAt, message?}`.
/// `state` is `ok`, `stale`, `error`, `unavailable` or `not-set-up`; times are Unix seconds.
public enum PlanCards {
    /// Figures older than this are marked stale.
    public static let staleAfter: TimeInterval = 5 * 3600

    static func card(id: String, title: String, kind: String, state: String, windows: [JSON]? = nil,
                     balance: JSON? = nil, spent: JSON? = nil, updatedAt: Int? = nil, message: String? = nil,
                     extra: KeyValuePairs<String, JSON> = [:]) -> JSON {
        var o = JSONObject(["id": .string(id), "title": .string(title), "kind": .string(kind), "state": .string(state)])
        if let windows { o["windows"] = .array(windows) }
        if let balance { o["balance"] = balance }
        if let spent { o["spent"] = spent }
        o["updatedAt"] = JSON(updatedAt)
        if let message { o["message"] = .string(message) }
        for (k, v) in extra { o[k] = v }
        return .object(o)
    }

    static func window(_ label: String, used: JSON, resetsAt: Int?) -> JSON {
        ["label": .string(label), "usedPercent": used, "resetsAt": JSON(resetsAt)]
    }

    /// Drops windows that have reset since they were reported, and says whether what's left is stale.
    static func current(_ windows: [(json: JSON, resetsAt: Int?)], updatedAt: Int, now: Date) -> (windows: [JSON], stale: Bool) {
        let t = Int(now.timeIntervalSince1970)
        let live = windows.filter { ($0.resetsAt ?? Int.max) > t }.map(\.json)
        return (live, live.isEmpty || now.timeIntervalSince1970 - Double(updatedAt) > staleAfter)
    }

    public static func antigravity() -> JSON {
        card(id: "antigravity", title: "Antigravity", kind: "plan", state: "unavailable",
             message: "Antigravity doesn't share its limits on this Mac.")
    }
}

/// Grok Bot's included-plan window, from the weekly usage cache it writes for each signed-in account.
///
/// Grok Bot stores client state as one JSON blob per key under
/// `~/Library/Application Support/Grok Bot/sand-client-persistence`. The file name is the unpadded base32
/// (alphabet `a-z2-7`) of the key. The usage key is
/// `sand.client.slice.account.<account>.weekly-usage.cache` (checked against Grok Bot 1.4.0). Only files
/// whose decoded name is that key are opened; the other blobs are left alone. A present reading looks like
/// `{"schemaVersion":3,"value":{"kind":"present","reading":{"usage":{"percentUsed":0-100,"nextResetMs":ms|null},
/// "readAtMs":ms}}}`. `percentUsed` is already a percentage, and `nextResetMs` is the plan window's reset.
public enum GrokBotLimits {
    static let keyPrefix = "sand.client.slice.account."
    static let keySuffix = ".weekly-usage.cache"
    static let maxBytes = 64 * 1024
    static let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")

    struct Reading {
        var used: JSON
        var resetMs: Double?
        var readAtMs: Double
    }

    public static func read(paths: HivePaths, now: Date) -> JSON {
        guard let reading = latest(in: paths.grokBotPersistence) else {
            return PlanCards.card(id: "grokbot", title: "Grok Bot plan", kind: "plan", state: "unavailable",
                                  message: "Grok Bot hasn't saved plan usage on this Mac yet.")
        }
        let resets = reading.resetMs.map { Int($0 / 1000) }
        let updated = Int(reading.readAtMs / 1000)
        let windows = [(PlanCards.window("Weekly", used: reading.used, resetsAt: resets), resets)]
        let (live, stale) = PlanCards.current(windows, updatedAt: updated, now: now)
        return PlanCards.card(id: "grokbot", title: "Grok Bot plan", kind: "plan", state: stale ? "stale" : "ok",
                              windows: live, updatedAt: updated,
                              message: stale ? "From the last plan usage Grok Bot saved." : nil)
    }

    /// The newest present reading. File names are decoded first, so unrelated blobs are never opened.
    static func latest(in folder: URL) -> Reading? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        var best: Reading?
        for name in names {
            guard let key = persistenceKey(filename: name),
                  key.hasPrefix(keyPrefix), key.hasSuffix(keySuffix) else { continue }
            let url = folder.appending(path: name, directoryHint: .notDirectory)
            guard let reading = readBlob(url), best == nil || reading.readAtMs > best!.readAtMs else { continue }
            best = reading
        }
        return best
    }

    static func readBlob(_ url: URL) -> Reading? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        guard size > 0, size <= UInt64(maxBytes) else { return nil }
        try? handle.seek(toOffset: 0)
        guard let data = try? handle.readToEnd(),
              let saved = try? JSON.parse(data),
              saved["value"]?["kind"] == "present",
              let usage = saved["value"]?["reading"]?["usage"],
              let used = usage["percentUsed"], let percent = used.number, percent >= 0, percent.isFinite,
              let readAt = saved["value"]?["reading"]?["readAtMs"]?.number, readAt.isFinite else { return nil }
        let reset = usage["nextResetMs"]
        let resetMs: Double? = (reset == nil || reset?.isNull == true) ? nil : reset?.number
        guard resetMs == nil || resetMs?.isFinite == true else { return nil }
        return Reading(used: used, resetMs: resetMs, readAtMs: readAt)
    }

    /// The key Grok Bot encoded into a `.blob` file name, or nil when the name isn't that encoding.
    static func persistenceKey(filename: String) -> String? {
        guard filename.hasSuffix(".blob") else { return nil }
        let body = filename.dropLast(".blob".count)
        guard !body.isEmpty else { return nil }
        var acc = 0
        var bits = 0
        var bytes = [UInt8]()
        bytes.reserveCapacity(body.count * 5 / 8)
        for character in body {
            guard let index = alphabet.firstIndex(of: character) else { return nil }
            acc = (acc << 5) | index
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8((acc >> bits) & 0xff))
                acc &= bits > 0 ? (1 << bits) - 1 : 0
            }
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    /// The `.blob` name Grok Bot would give `key`. Tests use it to write a fixture the reader can find.
    static func persistenceFilename(forKey key: String) -> String {
        var acc = 0
        var bits = 0
        var name = ""
        for byte in key.utf8 {
            acc = (acc << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                name.append(alphabet[(acc >> bits) & 31])
            }
            acc &= bits > 0 ? (1 << bits) - 1 : 0
        }
        if bits > 0 { name.append(alphabet[(acc << (5 - bits)) & 31]) }
        return name + ".blob"
    }
}

/// The Claude plan's 5-hour and weekly windows, saved by the opt-in status line script.
public enum ClaudeLimits {
    static let labels = [("five_hour", "5-hour"), ("seven_day", "Weekly"), ("spend_limit", "Spend limit")]

    public static func read(paths: HivePaths, now: Date) -> JSON {
        let installed = StatusLineInstaller(paths: paths).isInstalled
        let extra: KeyValuePairs<String, JSON> = ["installed": .bool(installed)]
        guard let data = FileManager.default.contents(atPath: paths.claudeLimitsFile.path),
              let saved = try? JSON.parse(data), let limits = saved["rate_limits"]?.object,
              let savedAt = saved["savedAt"]?.int else {
            if installed {
                return PlanCards.card(id: "claude", title: "Claude plan", kind: "plan", state: "unavailable",
                                      message: "Waiting for a Claude Code session in a terminal to report your limits.",
                                      extra: extra)
            }
            return PlanCards.card(id: "claude", title: "Claude plan", kind: "plan", state: "not-set-up",
                                  message: "Set up the Claude status line to see your plan limits. It updates while you use Claude Code in a terminal.",
                                  extra: extra)
        }
        var windows: [(JSON, Int?)] = []
        for (key, label) in labels {
            guard let w = limits[key], let used = w["used_percentage"], used.number != nil else { continue }
            let resets = w["resets_at"]?.number.map { Int($0) }
            windows.append((PlanCards.window(label, used: used, resetsAt: resets), resets))
        }
        let (live, stale) = PlanCards.current(windows, updatedAt: savedAt, now: now)
        return PlanCards.card(id: "claude", title: "Claude plan", kind: "plan", state: stale ? "stale" : "ok",
                              windows: live, updatedAt: savedAt,
                              message: stale ? "Last reported by a Claude Code session in a terminal." : nil,
                              extra: extra)
    }
}

/// Codex's primary and secondary windows, from the latest `token_count` event that carried `rate_limits` in the
/// newest `~/.codex/sessions/**/rollout-*.jsonl`.
///
/// Shape (codex-rs, checked 2026-11-17: https://github.com/openai/codex/blob/main/codex-rs/protocol/src/protocol.rs
/// `TokenCountEvent`, `RateLimitSnapshot`, `RateLimitWindow`; rollout envelope in codex-rs/history/src/rollout_payload.rs;
/// token_count events are persisted per codex-rs/rollout/src/policy.rs):
/// `{"timestamp": "...Z", "type": "event_msg", "payload": {"type": "token_count", "info": ..., "rate_limits":
/// {"primary": {"used_percent": 0-100, "window_minutes": n|null, "resets_at": unix s|null}, "secondary": ...,
/// "plan_type": ...}}}`. Older Codex versions wrote `resets_in_seconds` instead of `resets_at`.
public enum CodexLimits {
    static let tailBytes = 512 * 1024

    public static func label(minutes: Int?) -> String {
        guard let m = minutes, m > 0 else { return "Window" }
        if m == 10_080 { return "Weekly" }
        if m % 1440 == 0 { return "\(m / 1440)-day" }
        if m % 60 == 0 { return "\(m / 60)-hour" }
        return "\(m)-minute"
    }

    public static func read(paths: HivePaths, now: Date) -> JSON {
        for file in newestRollouts(paths.codexSessions, limit: 5) {
            guard let (event, time) = latestRateLimits(file) else { continue }
            var windows: [(JSON, Int?)] = []
            for key in ["primary", "secondary"] {
                guard let w = event[key], let used = w["used_percent"], used.number != nil else { continue }
                var resets = w["resets_at"]?.number.map { Int($0) }
                if resets == nil, let left = w["resets_in_seconds"]?.number { resets = time + Int(left) }
                let minutes = w["window_minutes"]?.number.map { Int($0) }
                windows.append((PlanCards.window(label(minutes: minutes), used: used, resetsAt: resets), resets))
            }
            guard !windows.isEmpty else { continue }
            let (live, stale) = PlanCards.current(windows, updatedAt: time, now: now)
            return PlanCards.card(id: "codex", title: "Codex plan", kind: "plan", state: stale ? "stale" : "ok",
                                  windows: live, updatedAt: time,
                                  message: stale ? "From your last Codex session." : nil)
        }
        return PlanCards.card(id: "codex", title: "Codex plan", kind: "plan", state: "unavailable",
                              message: "No Codex session has reported limits yet.")
    }

    /// Rollout files, most recently changed first (newest name first on a tie).
    static func newestRollouts(_ root: URL, limit: Int) -> [URL] {
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey],
                                                     options: [.skipsHiddenFiles]) else { return [] }
        var found: [(URL, Date)] = []
        for case let url as URL in e where url.lastPathComponent.hasPrefix("rollout-") && url.pathExtension == "jsonl" {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            found.append((url, date))
        }
        found.sort { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.lastPathComponent > $1.0.lastPathComponent }
        return found.prefix(limit).map(\.0)
    }

    /// The last `rate_limits` object in a rollout's tail, with its line's time.
    static func latestRateLimits(_ file: URL) -> (JSON, Int)? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0)
        let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
        for line in text.split(separator: "\n").reversed() where line.contains("\"rate_limits\"") {
            guard let json = try? JSON.parse(String(line)), json["type"] == "event_msg",
                  json["payload"]?["type"] == "token_count", let limits = json["payload"]?["rate_limits"],
                  limits.object != nil else { continue }
            let stamp = json["timestamp"]?.string ?? ""
            let date = (try? Date(stamp, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
                ?? (try? Date(stamp, strategy: .iso8601))
            guard let date else { continue }
            return (limits, Int(date.timeIntervalSince1970))
        }
        return nil
    }
}
