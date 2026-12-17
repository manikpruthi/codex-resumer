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
    /// Apple's SQLite can refuse a read-only open of a checkpointed WAL database
    /// after Codex removes the journal and shared-memory files.
    private final class ReadFiles {
        private let files = FileManager.default
        private var scratch: URL?
        private var snapshots: [String: Revision] = [:]

        private struct Revision: Equatable {
            let inode: NSNumber
            let size: NSNumber
            let modified: Date
        }

        deinit {
            if let scratch { try? files.removeItem(at: scratch) }
        }

        private func checkpoint(_ original: String) -> Revision? {
            guard !files.fileExists(atPath: original + "-wal"),
                  let attributes = try? files.attributesOfItem(atPath: original),
                  let inode = attributes[.systemFileNumber] as? NSNumber,
                  let size = attributes[.size] as? NSNumber,
                  let modified = attributes[.modificationDate] as? Date else { return nil }
            return Revision(inode: inode, size: size, modified: modified)
        }

        func uri(for original: String) -> String? {
            let source = URL(fileURLWithPath: original)
            if files.fileExists(atPath: original + "-wal") {
                return source.absoluteString + "?mode=ro"
            }
            // Clone only a checkpointed file. The immutable flag applies to our private copy.
            guard let revision = checkpoint(original) else { return nil }
            if scratch == nil {
                let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                guard (try? files.createDirectory(at: directory, withIntermediateDirectories: false,
                                                  attributes: [.posixPermissions: 0o700])) != nil else { return nil }
                scratch = directory
            }
            guard let copy = scratch?.appendingPathComponent(source.lastPathComponent),
                  copyfile(original, copy.path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 else { return nil }
            snapshots[original] = revision
            return copy.absoluteString + "?mode=ro&immutable=1"
        }

        var isCurrent: Bool {
            snapshots.allSatisfy { checkpoint($0.key) == $0.value }
        }
    }

    /// Chats whose most recent turn failed with `usageLimitExceeded` in the last 8 days.
    /// nil means the history could not be read.
    static func pausedChats(codexHome: String = codexHome, now: Date = Date()) -> [PausedChat]? {
        let history = codexHome + "/thread_history_1.sqlite"
        let state = codexHome + "/state_5.sqlite"
        guard FileManager.default.fileExists(atPath: history) else { return [] }
        let cutoff = Int64(now.timeIntervalSince1970) - 8 * 86400
        let files = ReadFiles()
        guard let uri = files.uri(for: history) else { return nil }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 2000)

        let hasState = FileManager.default.fileExists(atPath: state)
        if hasState {
            guard let stateURI = files.uri(for: state) else { return nil }
            let escapedURI = stateURI.replacingOccurrences(of: "'", with: "''")
            guard sqlite3_exec(db, "ATTACH DATABASE '\(escapedURI)' AS s", nil, nil, nil) == SQLITE_OK else { return nil }
        }

        let titleSQL = hasState
            ? "(SELECT COALESCE(NULLIF(name,''), NULLIF(title,''), id) FROM s.threads WHERE id = t.thread_id)"
            : "NULL"
        let archivedSQL = hasState
            ? "AND COALESCE((SELECT archived FROM s.threads WHERE id = t.thread_id), 0) = 0"
            : ""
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
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        var out: [PausedChat] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return files.isCurrent ? out : nil
            case SQLITE_ROW: break
            default: return nil
            }
            func col(_ i: Int32) -> String? {
                sqlite3_column_text(stmt, i).map { String(cString: $0) }
            }
            guard let tid = col(0), let turn = col(1) else { continue }
            let title = (col(2) ?? tid).split(separator: "\n").first.map(String.init) ?? tid
            out.append(PausedChat(threadID: tid, turnID: turn, title: title))
        }
    }

    static func recordedResume(for chat: PausedChat, message: String, codexHome: String = codexHome) -> Bool {
        let history = codexHome + "/thread_history_1.sqlite"
        let files = ReadFiles()
        guard let uri = files.uri(for: history) else { return false }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return false }
        let sql = """
            SELECT 1 FROM thread_turns AS failed
            JOIN thread_turns AS resumed ON resumed.thread_id = failed.thread_id
              AND resumed.rollout_ordinal > failed.rollout_ordinal
            JOIN thread_items AS message ON message.thread_id = resumed.thread_id
              AND message.turn_id = resumed.turn_id AND message.item_id = resumed.first_user_item_id
            WHERE failed.thread_id = ?1 AND failed.turn_id = ?2 AND message.item_type = 'userMessage'
              AND json_extract(message.item_json, '$.content[0].text') = ?3
            LIMIT 1
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, chat.threadID, -1, transient)
        sqlite3_bind_text(stmt, 2, chat.turnID, -1, transient)
        sqlite3_bind_text(stmt, 3, message, -1, transient)
        return sqlite3_step(stmt) == SQLITE_ROW && files.isCurrent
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
    let allowed: Bool?

    var limited: Bool {
        allowed != true || (primary?.usedPercent ?? 0) >= 100 || (secondary?.usedPercent ?? 0) >= 100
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
                      allowed: r["ordinaryUsageAllowed"] as? Bool)
    }
}
