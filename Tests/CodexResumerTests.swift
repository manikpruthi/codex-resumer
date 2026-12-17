import Foundation
import SQLite3

private var passed = 0
private var failed = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #fileID, line: Int = #line) {
    if condition() {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL [\(file):\(line)]: \(message)\n", stderr)
    }
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, file: String = #fileID, line: Int = #line) {
    if actual == expected {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL [\(file):\(line)]: \(message)\n  actual:   \(actual)\n  expected: \(expected)\n", stderr)
    }
}

private func loadResultFixture(_ name: String, from fixturesDir: String) -> [String: Any] {
    let url = URL(fileURLWithPath: fixturesDir).appendingPathComponent(name)
    let data = try! Data(contentsOf: url)
    let obj = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    return obj["result"] as! [String: Any]
}

private func execSQLiteFile(dbPath: String, sql: String) {
    var db: OpaquePointer?
    guard sqlite3_open(dbPath, &db) == SQLITE_OK else {
        fatalError("Failed to open sqlite db at \(dbPath)")
    }
    defer { sqlite3_close(db) }
    var errMsg: UnsafeMutablePointer<CChar>?
    if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
        let msg = errMsg.map { String(cString: $0) } ?? "unknown error"
        sqlite3_free(errMsg)
        fatalError("SQLite error in \(dbPath): \(msg)")
    }
}

@main
struct CodexResumerTests {
    static func main() {
        let fixturesDir = ProcessInfo.processInfo.environment["CODEX_RESUMER_FIXTURES_DIR"]
            ?? (FileManager.default.currentDirectoryPath + "/Tests/Fixtures")
        let anchorEpoch: Int64 = 1_797_000_000
        let anchorNow = Date(timeIntervalSince1970: TimeInterval(anchorEpoch))

        // 1. Offline reset timing fixtures
        do {
            let both = CodexCLI.parse(loadResultFixture("rate_limits_both_exhausted.json", from: fixturesDir))
            expect(both != nil, "both-exhausted fixture parses")
            if let both {
                expectEqual(both.limited, true, "both-exhausted is limited")
                expectEqual(both.resumeAt, Date(timeIntervalSince1970: 1_797_100_000), "picks later exhausted reset")
                expectEqual(
                    both.nextCheckDate(now: Date(timeIntervalSince1970: 1_796_999_000)),
                    Date(timeIntervalSince1970: 1_797_100_020),
                    "adds 20s grace period to latest exhausted reset"
                )
            }

            let primaryOnly = CodexCLI.parse(loadResultFixture("rate_limits_primary_only.json", from: fixturesDir))
            expect(primaryOnly != nil, "primary-only fixture parses")
            if let primaryOnly {
                expectEqual(primaryOnly.limited, true, "primary-only is limited")
                expectEqual(
                    primaryOnly.resumeAt,
                    Date(timeIntervalSince1970: 1_797_001_000),
                    "ignores non-exhausted secondary window even if its reset is later"
                )
                expectEqual(
                    primaryOnly.nextCheckDate(now: Date(timeIntervalSince1970: 1_797_000_995)),
                    Date(timeIntervalSince1970: 1_797_001_055),
                    "clamps nextCheckDate to at least now + 60s when reset is imminent"
                )
            }

            let disallowed = CodexCLI.parse(loadResultFixture("rate_limits_disallowed_no_window.json", from: fixturesDir))
            expect(disallowed != nil, "disallowed-no-window fixture parses")
            if let disallowed {
                expectEqual(disallowed.limited, true, "ordinaryUsageAllowed=false marks limited")
                expectEqual(disallowed.resumeAt, nil, "no exhausted window yields nil resumeAt")
                expectEqual(
                    disallowed.nextCheckDate(now: anchorNow),
                    anchorNow.addingTimeInterval(620),
                    "fallback resumeAt uses 600s + 20s grace"
                )
            }

            let recovered = CodexCLI.parse(loadResultFixture("rate_limits_recovered.json", from: fixturesDir))
            expect(recovered != nil, "recovered fixture parses")
            if let recovered {
                expectEqual(recovered.limited, false, "recovered fixture is not limited")
                expectEqual(recovered.resumeAt, nil, "recovered fixture has nil resumeAt")
            }

            expect(CodexCLI.parse([:]) == nil, "missing rateLimits returns nil")
            let unknown = CodexCLI.parse(["rateLimits": ["primary": ["usedPercent": 20]]])
            expect(unknown != nil && unknown?.allowed == nil, "missing usage permission is unknown, not granted")
        }

        // 2. Offline JSON-RPC round-trip via mock codex app-server
        do {
            let mockBin = fixturesDir + "/mock_codex_app_server.sh"
            expectEqual(
                CodexCLI.executable(env: ["CODEX_RESUMER_CODEX_BIN": mockBin]),
                mockBin,
                "executable(env:) honors CODEX_RESUMER_CODEX_BIN"
            )

            var fetched: Limits?
            let sem = DispatchSemaphore(value: 0)
            CodexCLI.readLimits(codexBin: mockBin) { limits in
                fetched = limits
                sem.signal()
            }
            while sem.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            expect(fetched != nil, "readLimits receives parsed response from offline mock app-server")
            expectEqual(fetched?.limited, true, "mock app-server response is limited")
            expectEqual(fetched?.resumeAt, Date(timeIntervalSince1970: 1_797_100_000), "mock app-server resumeAt matches fixture")

            var missingResult: Limits? = Limits(primary: nil, secondary: nil, allowed: false)
            let missingSem = DispatchSemaphore(value: 0)
            CodexCLI.readLimits(codexBin: fixturesDir + "/nonexistent_codex_bin") { limits in
                missingResult = limits
                missingSem.signal()
            }
            while missingSem.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            expect(missingResult == nil, "readLimits returns nil when codex binary cannot be spawned")
        }

        // 3. Offline SQLite session selection fixtures
        do {
            let fm = FileManager.default
            let tmpRoot = fm.temporaryDirectory.appendingPathComponent("codex-resumer-tests-\(UUID().uuidString)")
            try! fm.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tmpRoot) }

            let emptyDir = tmpRoot.appendingPathComponent("empty").path
            try! fm.createDirectory(atPath: emptyDir, withIntermediateDirectories: true)
            expectEqual(ChatDB.pausedChats(codexHome: emptyDir, now: anchorNow), [], "missing db returns empty list")

            let historySQL = try! String(contentsOfFile: fixturesDir + "/thread_history.sql", encoding: .utf8)
                .replacingOccurrences(of: "__NOW__", with: String(anchorEpoch))
            let stateSQL = try! String(contentsOfFile: fixturesDir + "/state.sql", encoding: .utf8)

            let historyOnlyDir = tmpRoot.appendingPathComponent("history-only").path
            try! fm.createDirectory(atPath: historyOnlyDir, withIntermediateDirectories: true)
            execSQLiteFile(dbPath: historyOnlyDir + "/thread_history_1.sqlite", sql: historySQL)

            let withoutState = ChatDB.pausedChats(codexHome: historyOnlyDir, now: anchorNow)
            expectEqual(
                withoutState?.map(\.threadID),
                ["thread-alpha", "thread-beta", "thread-gamma", "thread-archived"],
                "without state_5.sqlite, selects all non-stale latest-failed usageLimitExceeded threads in chronological order"
            )
            expectEqual(
                withoutState?.first?.title,
                "thread-alpha",
                "without state_5.sqlite, title falls back to threadID"
            )

            let fullDir = tmpRoot.appendingPathComponent("full").path
            try! fm.createDirectory(atPath: fullDir, withIntermediateDirectories: true)
            execSQLiteFile(dbPath: fullDir + "/thread_history_1.sqlite", sql: historySQL)
            execSQLiteFile(dbPath: fullDir + "/state_5.sqlite", sql: stateSQL)

            let selected = ChatDB.pausedChats(codexHome: fullDir, now: anchorNow)
            expectEqual(
                selected,
                [
                    PausedChat(threadID: "thread-alpha", turnID: "turn-a2", title: "Fix parser"),
                    PausedChat(threadID: "thread-beta", turnID: "turn-b1", title: "Fallback Title Beta"),
                    PausedChat(threadID: "thread-gamma", turnID: "turn-c1", title: "thread-gamma"),
                ],
                "with state_5.sqlite, excludes archived/recovered/other-error/stale threads and resolves title priority"
            )

            // 4. Selection, retry cap, and cooldown policy
            let eligible = ResumePolicy.eligibleChats(selected ?? [], attempts: ["turn-a2": 3, "turn-b1": 2])
            expectEqual(eligible.map(\.threadID), ["thread-beta", "thread-gamma"], "drops turns with >= 3 attempts")

            let chosen = ResumePolicy.selectedChats(eligible, excluded: ["thread-gamma"])
            expectEqual(chosen.map(\.threadID), ["thread-beta"], "drops user-excluded thread IDs")

            let cooled = ResumePolicy.dueChats(
                selected ?? [],
                lastAttempt: [
                    "thread-alpha": anchorNow.addingTimeInterval(-300),
                    "thread-beta": anchorNow.addingTimeInterval(-901),
                ],
                now: anchorNow,
                force: false
            )
            expectEqual(cooled.map(\.threadID), ["thread-beta", "thread-gamma"], "respects 900s per-thread cooldown")

            let forced = ResumePolicy.dueChats(
                selected ?? [],
                lastAttempt: ["thread-alpha": anchorNow.addingTimeInterval(-10)],
                now: anchorNow,
                force: true
            )
            expectEqual(forced.map(\.threadID), ["thread-alpha", "thread-beta", "thread-gamma"], "force bypasses cooldown")
        }

        print("Tests complete: \(passed) passed, \(failed) failed")
        if failed > 0 { exit(1) }
    }
}
