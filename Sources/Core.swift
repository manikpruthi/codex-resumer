import Darwin
import Foundation
import SQLite3

// MARK: - Settings

enum Settings {
    private static let d = UserDefaults.standard
    static var enabled: Bool {
        get { d.object(forKey: "enabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "enabled") }
    }
    /// Thread ids the user unticked: listed in the menu but never resumed.
    static var excluded: Set<String> {
        get { Set(d.stringArray(forKey: "excluded") ?? []) }
        set { d.set(Array(newValue), forKey: "excluded") }
    }
    static var message: String {
        get { d.string(forKey: "message") ?? "continue" }
        set { d.set(newValue, forKey: "message") }
    }
}

let codexHome: String = {
    if let env = ProcessInfo.processInfo.environment["CODEX_HOME"], !env.isEmpty {
        return env
    }
    return NSHomeDirectory() + "/.codex"
}()
let codexBundleID = "com.openai.codex"

// MARK: - Paused chats (SQLite)

struct PausedChat: Equatable {
    let threadID: String
    let turnID: String
    let title: String
}

enum ChatDB {
    /// Chats whose most recent turn failed with `usageLimitExceeded` in the last 8 days.
    static func pausedChats(codexHome: String = codexHome, now: Date = Date()) -> [PausedChat] {
        let path = codexHome + "/thread_history_1.sqlite"
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db); return []
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)
        let state = (codexHome + "/state_5.sqlite").replacingOccurrences(of: "'", with: "''")
        let hasState = sqlite3_exec(db, "ATTACH DATABASE '\(state)' AS s", nil, nil, nil) == SQLITE_OK

        let titleSQL = hasState
            ? "(SELECT COALESCE(NULLIF(name,''), NULLIF(title,''), id) FROM s.threads WHERE id = t.thread_id)"
            : "NULL"
        let archivedSQL = hasState
            ? "AND COALESCE((SELECT archived FROM s.threads WHERE id = t.thread_id), 0) = 0"
            : ""
        let cutoff = Int64(now.timeIntervalSince1970) - 8 * 86400
        let sql = """
            SELECT t.thread_id, t.turn_id, \(titleSQL)
            FROM thread_turns t
            WHERE t.status = 'failed'
              AND t.error_json LIKE '%usageLimitExceeded%'
              AND t.started_at > \(cutoff)
              AND t.rollout_ordinal = (SELECT MAX(rollout_ordinal) FROM thread_turns x
                                       WHERE x.thread_id = t.thread_id)
              \(archivedSQL)
            ORDER BY t.started_at
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [PausedChat] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            func col(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            guard let tid = col(0), let turn = col(1) else { continue }
            let title = (col(2) ?? tid).split(separator: "\n").first.map(String.init) ?? tid
            out.append(PausedChat(threadID: tid, turnID: turn, title: title))
        }
        return out
    }
}

// MARK: - Rate limits (codex app-server)

struct Window: Equatable {
    let usedPercent: Double
    let resetsAt: Date?
    let minutes: Int
}

struct Limits: Equatable {
    let primary: Window?
    let secondary: Window?
    let allowed: Bool

    var limited: Bool {
        !allowed || (primary?.usedPercent ?? 0) >= 100 || (secondary?.usedPercent ?? 0) >= 100
    }
    /// When every exhausted window has reset.
    var resumeAt: Date? {
        [primary, secondary].compactMap { $0 }
            .filter { $0.usedPercent >= 100 }
            .compactMap(\.resetsAt).max()
    }
    /// Next wall-clock time to re-check limits when still limited.
    func nextCheckDate(now: Date = Date()) -> Date {
        let at = resumeAt ?? now.addingTimeInterval(600)
        return max(at.addingTimeInterval(20), now.addingTimeInterval(60))
    }
}

// MARK: - Selection & retry policy

enum ResumePolicy {
    static let maxAttemptsPerTurn = 3
    static let threadCooldown: TimeInterval = 900

    static func eligibleChats(_ chats: [PausedChat], attempts: [String: Int]) -> [PausedChat] {
        chats.filter { (attempts[$0.turnID] ?? 0) < maxAttemptsPerTurn }
    }

    static func selectedChats(_ chats: [PausedChat], excluded: Set<String>) -> [PausedChat] {
        chats.filter { !excluded.contains($0.threadID) }
    }

    static func dueChats(
        _ selected: [PausedChat],
        lastAttempt: [String: Date],
        now: Date = Date(),
        force: Bool = false
    ) -> [PausedChat] {
        selected.filter { force || now.timeIntervalSince(lastAttempt[$0.threadID] ?? .distantPast) > threadCooldown }
    }
}

enum CodexCLI {
    static func executable(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        let fm = FileManager.default
        if let override = env["CODEX_RESUMER_CODEX_BIN"], !override.isEmpty,
           fm.isExecutableFile(atPath: override) {
            return override
        }
        let home = NSHomeDirectory()
        let candidates = [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "/opt/homebrew/bin/codex", "/usr/local/bin/codex",
            home + "/.local/bin/codex", home + "/.npm-global/bin/codex", home + "/.bun/bin/codex",
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    /// Spawns `codex app-server`, asks for account/rateLimits/read, and exits. Runs off the main thread.
    static func readLimits(codexBin: String? = nil, completion: @escaping (Limits?) -> Void) {
        guard let exe = codexBin ?? executable() else { completion(nil); return }
        DispatchQueue.global(qos: .utility).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = ["app-server"]
            let input = Pipe(), output = Pipe()
            p.standardInput = input
            p.standardOutput = output
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { DispatchQueue.main.async { completion(nil) }; return }

            let requests = [
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"codex-resumer","version":"1.0"}}}"#,
                #"{"jsonrpc":"2.0","method":"initialized"}"#,
                #"{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read"}"#,
            ].joined(separator: "\n") + "\n"
            input.fileHandleForWriting.write(requests.data(using: .utf8)!)

            // Watchdog: closing the process ends the blocking read below.
            let watchdog = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: watchdog)

            var buffer = Data()
            var result: Limits?
            let reader = output.fileHandleForReading
            readLoop: while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<nl]
                    buffer.removeSubrange(buffer.startIndex...nl)
                    guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          (obj["id"] as? Int) == 2 else { continue }
                    result = parse(obj["result"] as? [String: Any])
                    break readLoop
                }
            }
            watchdog.cancel()
            try? input.fileHandleForWriting.close()
            if p.isRunning { p.terminate() }
            buffer = Data()
            DispatchQueue.main.async {
                completion(result)
                malloc_zone_pressure_relief(nil, 0) // hand the JSON scratch pages back to the OS
            }
        }
    }

    static func parse(_ r: [String: Any]?) -> Limits? {
        guard let r, let rl = r["rateLimits"] as? [String: Any] else { return nil }
        func window(_ key: String) -> Window? {
            guard let w = rl[key] as? [String: Any] else { return nil }
            let used = (w["usedPercent"] as? NSNumber)?.doubleValue ?? 0
            let at = (w["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            return Window(usedPercent: used, resetsAt: at,
                          minutes: (w["windowDurationMins"] as? NSNumber)?.intValue ?? 0)
        }
        return Limits(primary: window("primary"), secondary: window("secondary"),
                      allowed: r["ordinaryUsageAllowed"] as? Bool ?? true)
    }
}
