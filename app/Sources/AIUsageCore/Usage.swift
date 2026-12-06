import Foundation

/// ccusage `daily --json --by-agent` output. Every field optional: decode defensively.
public struct UsageReport: Decodable, Sendable {
    public var daily: [Day]

    public struct Day: Decodable, Sendable {
        public var period: String?
        public var date: String?          // older ccusage versions
        public var totalCost: Double?
        public var agents: [Agent]?
        public var metadata: Metadata?

        public var day: String { period ?? date ?? "" }
    }
    public struct Agent: Decodable, Sendable {
        public var agent: String?
        public var totalCost: Double?
    }
    public struct Metadata: Decodable, Sendable {
        public var agents: [String]?
    }

    enum CodingKeys: String, CodingKey { case daily }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        daily = try c.decodeIfPresent([Day].self, forKey: .daily) ?? []
    }

    public static func decode(_ data: Data) throws -> UsageReport {
        try JSONDecoder().decode(UsageReport.self, from: SSHCommand.extractJSON(data))
    }

    /// Cost per tool per day: ["2026-11-14": ["claude": 52.4, ...]].
    public var costsByDay: [String: [String: Double]] {
        var out: [String: [String: Double]] = [:]
        for d in daily {
            var m: [String: Double] = [:]
            if let agents = d.agents, !agents.isEmpty {
                for a in agents { m[a.agent ?? "unknown", default: 0] += a.totalCost ?? 0 }
            } else if let cost = d.totalCost {
                // No per-agent split: attribute to the only agent, else "all".
                let ids = d.metadata?.agents ?? []
                m[ids.count == 1 ? ids[0] : "all", default: 0] += cost
            }
            out[d.day, default: [:]].merge(m, uniquingKeysWith: +)
        }
        return out
    }
}

/// Codex at a company's own credit price instead of public API prices. OpenAI's Codex rate card
/// prices every model at exactly 25 credits per API dollar, so one credit is worth $0.04 of API
/// value, and ccusage's API cost converts straight to credits without a per-model table.
public struct CodexPricing: Equatable, Sendable {
    public static let publicDollarsPerCredit = 0.04
    /// Nil means public API prices.
    public var dollarsPerCredit: Double?

    public init(dollarsPerCredit: Double?) { self.dollarsPerCredit = dollarsPerCredit }

    public static func credits(apiCost: Double) -> Double { apiCost / publicDollarsPerCredit }

    public func cost(apiCost: Double) -> Double {
        guard let rate = dollarsPerCredit else { return apiCost }
        return Self.credits(apiCost: apiCost) * rate
    }

    /// The same day -> tool -> $ map with Codex at this price; other tools unchanged.
    public func apply(_ costs: [String: [String: Double]]) -> [String: [String: Double]] {
        guard dollarsPerCredit != nil else { return costs }
        return costs.mapValues { tools in
            var m = tools
            if let c = m["codex"] { m["codex"] = cost(apiCost: c) }
            return m
        }
    }

    /// What someone typed as a $ per credit ("0.03", "$0.025", " 0,03 "), or nil if it isn't a
    /// positive price under $10 with at most 4 decimals.
    public static func parseRate(_ text: String) -> Double? {
        var s = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        if s.hasPrefix("$") { s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces) }
        guard s.range(of: #"\A[0-9]*\.?[0-9]{0,4}\z"#, options: .regularExpression) != nil,
              let v = Double(s), v > 0, v < 10 else { return nil }
        return v
    }
}

public enum Tools {
    public static func name(_ id: String) -> String {
        switch id {
        case "claude": "Claude Code"
        case "codex": "Codex"
        case "gemini": "Gemini CLI"
        case "opencode": "OpenCode"
        case "copilot": "Copilot CLI"
        case "amp": "Amp"
        case "droid": "Droid"
        default: id.prefix(1).uppercased() + id.dropFirst()
        }
    }
}

public enum CCUsageVersion {
    /// The version from `ccusage --version` output ("ccusage 20.0.51"). npx may print
    /// noise first, so the last matching line wins.
    public static func parse(_ output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline).reversed() {
            let parts = line.split(separator: " ")
            if parts.count == 2, parts[0] == "ccusage", let v = validated(String(parts[1])) { return v }
        }
        return nil
    }

    /// `version` if it's plain semver. It's passed to npx as `ccusage@<version>`, where anything
    /// else (a path, URL or git spec) could install something other than ccusage from npm.
    public static func validated(_ version: String) -> String? {
        version.range(of: #"\A[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?\z"#, options: .regularExpression) != nil ? version : nil
    }

    /// Releases worth trying when `@latest` fails, newest first: stable semver only, minus any
    /// already tried. Pass the `latest` tag in `tried`: some setups (a corporate npm filter, say)
    /// hide new releases from the list but not from the tag, so the newest *listed* is often fine.
    public static func candidates(_ versions: [String], excluding tried: Set<String>, limit: Int) -> [String] {
        let stable = versions.compactMap(validated).filter { !$0.contains("-") }
            .sorted { Version.isNewer($0, than: $1) }
        return Array(stable.filter { !tried.contains($0) }.prefix(limit))
    }
}

/// `npm view <package> versions dist-tags --json`, as this Mac's npm sees it. The versions list
/// is what npm will actually install here, which can be less than the public registry shows.
public struct NPMPackageInfo: Equatable, Sendable {
    public var versions: [String]
    public var latest: String?

    public init(versions: [String], latest: String?) { self.versions = versions; self.latest = latest }

    public static func parse(_ json: Data) -> NPMPackageInfo? {
        guard let obj = try? JSONSerialization.jsonObject(with: json, options: .fragmentsAllowed) else { return nil }
        if let d = obj as? [String: Any] {
            let v = (d["versions"] as? [String]) ?? (d["versions"] as? String).map { [$0] } ?? []
            return NPMPackageInfo(versions: v, latest: (d["dist-tags"] as? [String: Any])?["latest"] as? String)
        }
        // Asked for `versions` alone: an array, or a bare string when there's one.
        if let v = (obj as? [String]) ?? (obj as? String).map({ [$0] }) { return NPMPackageInfo(versions: v, latest: nil) }
        return nil
    }
}

public enum NPMError {
    /// A short reason from a failed npx/npm run's stderr, e.g. "No matching version found for
    /// ccusage@9.0.0. (ETARGET)". npm prints its log path last, so the last line alone says nothing.
    public static func summary(_ stderr: String) -> String? {
        let lines = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        var code: String?
        var message: String?
        for line in lines {
            guard let body = stripPrefix(line) else { continue }
            if body.hasPrefix("code ") { code = code ?? String(body.dropFirst(5)); continue }
            if message == nil, !isNoise(body) { message = dropHeading(body) }
        }
        if message == nil, code == nil {
            // Not npm's format: the last line that isn't npm's log pointer.
            return lines.last { !$0.isEmpty && !isNoise(stripPrefix($0) ?? $0) }.map { String($0.prefix(200)) }
        }
        let text = [message, code.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
        return String(text.prefix(200))
    }

    private static func stripPrefix(_ line: String) -> String? {
        for p in ["npm error ", "npm ERR! "] where line.hasPrefix(p) {
            return String(line.dropFirst(p.count)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    private static func isNoise(_ body: String) -> Bool {
        let skip = ["A complete log of this run", "Log files were not written", "In most cases", "syscall ", "errno ", "path "]
        return body.isEmpty || skip.contains { dropHeading(body).hasPrefix($0) || body.hasPrefix($0) }
    }

    /// npm tags lines with a lowercase or numeric heading ("notarget No matching…", "403 403 Forbidden…").
    private static func dropHeading(_ body: String) -> String {
        let parts = body.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, let next = parts[1].first, next.isUppercase || next.isNumber,
              parts[0].allSatisfy({ $0.isLowercase || $0.isNumber }) else { return body }
        return parts[1]
    }
}

/// Automatic updates never give up on a version; they back off instead, so a failing install
/// (or one that somehow relaunches the old app) can't run every minute or on every launch.
public enum AutoUpdate {
    /// Wait before the next try after `attempts` tries: none, then 1h, 2h, 4h, 8h, 16h, then daily.
    public static func wait(afterAttempts attempts: Int) -> TimeInterval {
        guard attempts > 0 else { return 0 }
        return min(3_600 * pow(2, Double(min(attempts - 1, 10))), 86_400)
    }

    public static func isDue(attempts: Int, lastTry: Date?, now: Date = Date()) -> Bool {
        guard let lastTry else { return true }
        return now.timeIntervalSince(lastTry) >= wait(afterAttempts: attempts)
    }
}

public enum Version {
    /// "20261114.2.0" (npm form) -> "20261114.2" (the form people see).
    public static func display(_ v: String) -> String {
        v.hasSuffix(".0") && v.split(separator: ".").count == 3 ? String(v.dropLast(2)) : v
    }

    /// The newest stable version in `versions` above `current`, or nil if there's none.
    /// "20261125.2.0" (npm) and "20261125.2" (app) count as the same version.
    public static func newestUpdate(in versions: [String], current: String) -> String? {
        versions.compactMap(CCUsageVersion.validated).filter { !$0.contains("-") && isNewer($0, than: current) }
            .max { isNewer($1, than: $0) }
    }

    /// Numeric part-by-part compare of date-based versions like 20261114.0.0.
    public static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0, y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}

public struct RemoteHost: Codable, Equatable, Identifiable, Sendable {
    public var host: String
    public var enabled: Bool
    public var id: String { host }

    public init(host: String, enabled: Bool = true) {
        self.host = host
        self.enabled = enabled
    }

    /// Validates an SSH host alias or `user@host` spec without allowing options or shell metacharacters.
    public static func validated(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 253, !trimmed.hasPrefix("-") else { return nil }
        let pattern = #"\A([A-Za-z0-9][A-Za-z0-9._-]*@)?[A-Za-z0-9][A-Za-z0-9._-]*\z"#
        guard trimmed.range(of: pattern, options: .regularExpression) != nil else { return nil }
        return trimmed
    }

    /// Deterministic, filesystem-safe, collision-resistant cache filename for a host spec.
    public static func cacheFilename(for host: String) -> String {
        let mapped = String(host.map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "_" || ch == "-")) ? ch : "_"
        })
        let noLeadingDots = String(mapped.drop { $0 == "." })
        let prefix = noLeadingDots.isEmpty ? "host" : String(noLeadingDots.prefix(40))
        return "ssh-\(prefix)-\(fnv1a64Hex(host)).json"
    }

    private static func fnv1a64Hex(_ s: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in s.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        let hex = String(hash, radix: 16, uppercase: false)
        return String(repeating: "0", count: max(0, 16 - hex.count)) + hex
    }
}

public enum UsageMerge {
    /// Sums `day -> tool -> USD` maps across multiple machines.
    public static func merge(_ sources: [[String: [String: Double]]]) -> [String: [String: Double]] {
        var out: [String: [String: Double]] = [:]
        for source in sources {
            for (day, tools) in source where !day.isEmpty {
                out[day, default: [:]].merge(tools, uniquingKeysWith: +)
            }
        }
        return out
    }
}

public enum SSHCommand {
    /// Strips leading MOTD/banner lines before the JSON payload so SSH banners don't break decoding.
    public static func extractJSON(_ data: Data) -> Data {
        let ws: Set<UInt8> = [0x20, 0x09, 0x0D, 0x0A]
        if let first = data.first(where: { !ws.contains($0) }),
           first == UInt8(ascii: "{") || first == UInt8(ascii: "[") {
            return data
        }
        let openBrace = UInt8(ascii: "{")
        let newline = UInt8(ascii: "\n")
        for i in data.indices where data[i] == openBrace {
            if i == data.startIndex || data[data.index(before: i)] == newline {
                return Data(data[i...])
            }
        }
        return data
    }

    public static func validatedTimezone(_ tz: String) -> String? {
        guard !tz.hasPrefix("-"),
              tz.range(of: #"\A[A-Za-z0-9_/+.-]{1,64}\z"#, options: .regularExpression) != nil
        else { return nil }
        return tz
    }

    public static func validatedDate(_ yyyymmdd: String) -> String? {
        yyyymmdd.range(of: #"\A[0-9]{8}\z"#, options: .regularExpression) != nil ? yyyymmdd : nil
    }

    /// macOS Unix domain sockets (`sun_path`) are capped at 104 bytes; OpenSSH appends `/`,
    /// a 40-char `%C` hash, a 17-char temporary bind suffix (`.XXXXXXXXXXXXXXXX`), and NUL.
    public static func fitsControlPath(_ dir: String) -> Bool {
        dir.utf8.count + 60 <= 104
    }

    /// Builds a POSIX `sh -c '...'` command with zero embedded single quotes so it runs across sh/bash/zsh/fish.
    public static func remoteCCUsageCommand(since: String, until: String, timezone: String?) -> String? {
        guard let s = validatedDate(since), let u = validatedDate(until) else { return nil }
        let tzFlag = timezone.flatMap(validatedTimezone).map { " --timezone \($0)" } ?? ""
        let flags = "daily --json --by-agent --since \(s) --until \(u)\(tzFlag)"
        let commonPaths = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "$HOME/.volta/bin",
            "$HOME/.fnm/current/bin",
            "$HOME/.bun/bin",
            "$HOME/.local/bin",
            "$HOME/.npm-global/bin",
            "$HOME/.asdf/shims",
            "$HOME/.mise/shims",
        ].joined(separator: ":")

        let body = [
            #"PATH="\#(commonPaths):$PATH""#,
            #"for nb in "$HOME"/.nvm/versions/node/*/bin; do [ -d "$nb" ] && PATH="$nb:$PATH"; done"#,
            #"if ! command -v npx >/dev/null 2>&1 && ! command -v bunx >/dev/null 2>&1 && ! command -v ccusage >/dev/null 2>&1 && [ -x "${SHELL:-}" ]; then p=$("$SHELL" -ilc "printf \"__AIUB_PATH__%s\\n\" \"\$PATH\"" 2>/dev/null | grep "^__AIUB_PATH__" | tail -n 1); p=${p#__AIUB_PATH__}; [ -n "$p" ] && PATH="$p:$PATH"; fi"#,
            #"if [ -z "${CLAUDE_CONFIG_DIR:-}" ]; then cd_dirs=""; for d in "$HOME"/.claude*; do [ -d "$d" ] || continue; if [ -d "$d/projects" ] || [ -f "$d/settings.json" ]; then cd_dirs="${cd_dirs:+$cd_dirs,}$d"; fi; done; [ -n "$cd_dirs" ] && export CLAUDE_CONFIG_DIR="$cd_dirs"; fi"#,
            "export PATH",
            "if command -v npx >/dev/null 2>&1; then exec npx --yes ccusage@latest \(flags); elif command -v bunx >/dev/null 2>&1; then exec bunx ccusage@latest \(flags); elif command -v ccusage >/dev/null 2>&1; then exec ccusage \(flags); else echo \"ccusage/npx not found on remote PATH\" >&2; exit 127; fi",
        ].joined(separator: "; ")

        return "sh -c '\(body)'"
    }

    public static func sshArgs(host: String, remoteCommand: String, controlPath: String? = nil) -> [String] {
        var args = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=8",
            "-o", "ServerAliveInterval=5",
            "-o", "ServerAliveCountMax=2",
            "-o", "LogLevel=ERROR",
            "-T",
        ]
        if let controlPath {
            args += [
                "-o", "ControlMaster=auto",
                "-o", "ControlPersist=10m",
                "-o", "ControlPath=\(controlPath)",
            ]
        }
        args += ["--", host, remoteCommand]
        return args
    }

    public static func errorSummary(_ stderr: String, exitCode: Int32, host: String? = nil) -> String {
        let target = host ?? "<host>"
        if stderr.contains("Permission denied") {
            return "SSH key not set up — run `ssh-copy-id \(target)` in Terminal"
        }
        if stderr.contains("Host key verification failed") {
            return "Host not trusted yet — run `ssh \(target)` once in Terminal"
        }
        if stderr.contains("Could not resolve hostname") {
            return "Could not resolve hostname"
        }
        if stderr.contains("Connection refused") {
            return "Connection refused (is SSH / Remote Login enabled?)"
        }
        if stderr.contains("Connection timed out") || stderr.contains("Operation timed out") {
            return "Connection timed out"
        }
        if stderr.contains("No route to host") || stderr.contains("Network is unreachable") {
            return "Host unreachable"
        }
        if stderr.contains("ccusage/npx not found") {
            return "Node.js / ccusage not found on remote host"
        }
        if let summary = NPMError.summary(stderr), !summary.isEmpty {
            return summary
        }
        return "exit \(exitCode)"
    }
}
