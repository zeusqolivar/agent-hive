import Foundation

/// A browser cannot read the Antigravity desktop window's session cookies. Use a self-contained snapshot of
/// the same local transcript Agent Hive displays, with no scripts or network resources.
enum BrowserTranscript {
    static func render(title: String, items: [JSON]) -> String {
        let rows = items.map { item -> String in
            let kind = item["k"]?.string ?? ""
            let label = ["you": "You", "say": "Antigravity", "think": "Thinking", "cmd": "Command",
                         "file": "File", "tool": "Tool"][kind] ?? "Update"
            let time = item["t"]?.int.map { Date(timeIntervalSince1970: TimeInterval($0)).formatted(date: .omitted, time: .shortened) }
            let heading = escape([time, label, item["sub"]?.string].compactMap { $0 }.joined(separator: " · "))
            let text = ["text", "body", "out"].compactMap { item[$0]?.string }.filter { !$0.isEmpty }
            let blocks = text.map { "<pre>\(escape($0))</pre>" }.joined()
            return "<li><header>\(heading)</header>\(blocks)</li>"
        }.joined()
        let title = escape(title)
        return """
        <!doctype html>
        <html lang="en">
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
        <title>\(title) · Agent Hive</title>
        <style>
          :root { color-scheme: light dark; font: 16px/1.6 system-ui, sans-serif; }
          body { max-width: 58rem; margin: 3rem auto; padding: 0 1.25rem 2rem; }
          h1 { line-height: 1.2; overflow-wrap: anywhere; }
          ol { list-style: none; padding: 0; }
          li { border-top: 1px solid GrayText; padding: 1rem 0; }
          header { font-weight: 600; }
          pre { white-space: pre-wrap; overflow-wrap: anywhere; font: inherit; margin: .5rem 0; }
        </style>
        <main>
          <h1>\(title)</h1>
          <p>Transcript snapshot from Agent Hive</p>
          \(rows.isEmpty ? "<p>Nothing recorded yet.</p>" : "<ol>\(rows)</ol>")
        </main>
        </html>
        """
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
