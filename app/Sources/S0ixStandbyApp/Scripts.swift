import Foundation

/// One hint from macos/s0ix-suggest.sh --json. The script is the single
/// rules engine: the app shows what it says and adds no rules of its own.
struct Suggestion: Identifiable, Decodable, Hashable {
    let id: Int
    let text: String
    let more: [String]

    /// The script wraps lines for a terminal; join them into one paragraph.
    var paragraph: String { ([text] + more).joined(separator: " ") }

    /// First sentence (up to the first ": " or ". "), for a card title.
    var title: String {
        let p = paragraph
        for sep in [": ", ". "] {
            if let r = p.range(of: sep), p.distance(from: p.startIndex, to: r.lowerBound) < 90 {
                return String(p[..<r.lowerBound])
            }
        }
        return p.count > 90 ? String(p.prefix(87)) + "…" : p
    }

    /// The rest after the title.
    var body: String {
        let p = paragraph
        let t = title
        guard p.hasPrefix(t), p.count > t.count else { return "" }
        return p.dropFirst(t.count).trimmingCharacters(in: CharacterSet(charactersIn: ":. "))
    }
}

struct SuggestOutput: Decodable {
    let suggestions: [Suggestion]
    let alreadySet: [String]

    enum CodingKeys: String, CodingKey {
        case suggestions
        case alreadySet = "already_set"
    }
}

enum Scripts {
    /// The scripts shipped in the app, else the ones the package installs.
    static var directory: URL? {
        var candidates: [URL] = []
        if let res = Bundle.main.resourceURL { candidates.append(res.appendingPathComponent("scripts")) }
        candidates.append(URL(fileURLWithPath: "/Library/Application Support/S0ixStandby/scripts"))
        return candidates.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("s0ix-suggest.sh").path) }
    }

    /// The suggestions, or why there are none.
    static func suggest(network: Bool) -> (output: SuggestOutput?, error: String?) {
        guard let dir = directory else { return (nil, "The S0ixStandby scripts weren't found.") }
        let env = network ? [:] : ["S0IX_NO_NET": "1"]
        let r = Shell.run("/bin/bash", [dir.appendingPathComponent("s0ix-suggest.sh").path, "--json"],
                          environment: env, timeout: 60)
        // The JSON is the last line; anything before it is noise from a tool.
        guard let line = r.output.split(separator: "\n").last(where: { $0.hasPrefix("{") }),
              let data = String(line).data(using: .utf8) else {
            return (nil, "s0ix-suggest.sh gave no result (exit \(r.status)): "
                    + String(r.output.suffix(300)).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        do {
            return (try JSONDecoder().decode(SuggestOutput.self, from: data), nil)
        } catch {
            return (nil, "s0ix-suggest.sh output couldn't be read: \(error.localizedDescription)")
        }
    }

    /// s0ix-status.sh output, redacted for a GitHub issue. Without root the
    /// kernel-log section is shorter; the rest is the same.
    static func report() -> String {
        guard let dir = directory else { return "The S0ixStandby scripts weren't found." }
        let r = Shell.run("/bin/bash", [dir.appendingPathComponent("s0ix-status.sh").path],
                          environment: ["S0IX_NO_NET": "1"], timeout: 120)
        return Redactor.redact(r.output)
    }
}

/// Removes what identifies the machine or its owner before a report is shared.
enum Redactor {
    static func redact(_ text: String) -> String {
        var out = text
        let rules: [(String, String)] = [
            (#"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#, "<uuid>"),
            (#"0xffffff[0-9a-fA-F]{10}"#, "<kptr>"),
            (#"/Users/[^/\s"]+"#, "/Users/<user>"),
            (#"(?i)(serial[^=:\n]*[=:]\s*)"?[A-Z0-9]{8,}"?"#, "$1<serial>"),
        ]
        for (pattern, template) in rules {
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                              withTemplate: template)
        }
        let user = NSUserName()
        if user.count >= 3 { out = out.replacingOccurrences(of: user, with: "<user>") }
        if let host = Host.current().localizedName, host.count >= 3 {
            out = out.replacingOccurrences(of: host, with: "<computer>")
        }
        return out
    }
}
