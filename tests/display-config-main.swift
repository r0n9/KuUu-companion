import CoreGraphics
import Foundation

// 验证实际事务封装的错误传递与取消行为，不访问 WindowServer。
private enum TransactionSimulation {
    static var begin = CGError.success
    static var complete = CGError.success
    static var commits = 0
    static var cancellations = 0
}

func CGBeginDisplayConfiguration(_ configuration: UnsafeMutablePointer<CGDisplayConfigRef?>?) -> CGError {
    TransactionSimulation.begin
}

func CGCompleteDisplayConfiguration(_ configuration: CGDisplayConfigRef?, _ option: CGConfigureOption) -> CGError {
    TransactionSimulation.commits += 1
    return TransactionSimulation.complete
}

@discardableResult
func CGCancelDisplayConfiguration(_ configuration: CGDisplayConfigRef?) -> CGError {
    TransactionSimulation.cancellations += 1
    return .success
}

enum Log { static func info(_ message: String) {} }

@main struct DisplayConfigurationTests {
    static func main() {
        for error in [CGError.cannotComplete, CGError(rawValue: 1014)!] {
            TransactionSimulation.begin = error
            let result = applyDisplayConfig { _ in
                preconditionFailure("Configured after begin failed")
            }
            precondition(result == error)
        }
        precondition(TransactionSimulation.commits == 0 && TransactionSimulation.cancellations == 0)
        TransactionSimulation.begin = .success
        precondition(applyDisplayConfig { _ in .illegalArgument } == .illegalArgument)
        precondition(TransactionSimulation.commits == 0 && TransactionSimulation.cancellations == 1)
        TransactionSimulation.complete = CGError(rawValue: 1014)!
        precondition(applyDisplayConfig { _ in .success } == TransactionSimulation.complete)
        precondition(TransactionSimulation.commits == 1 && TransactionSimulation.cancellations == 2)
        TransactionSimulation.complete = .success
        precondition(applyDisplayConfig { _ in .success } == .success)
        precondition(TransactionSimulation.commits == 2 && TransactionSimulation.cancellations == 2)
        testLegacyConfigMigration()
        testPhysicalDisplayRestoreFallback()
        testWatchdogDefaultPolicy()
        print("PASS: display transactions preserve begin/configure/commit errors, cancel only failed transactions, migrate legacy config files safely, isolate invalid physical display IDs during restore, and default watchdog on with physical display disable")
    }

    private static func testWatchdogDefaultPolicy() {
        var cfg = AppConfig()
        precondition(!cfg.shouldRunWatchdog)
        cfg.disablePhysical = true
        precondition(cfg.shouldRunWatchdog)
        cfg.watchdogEnabled = false
        precondition(!cfg.shouldRunWatchdog)
        cfg.disablePhysical = false
        cfg.watchdogEnabled = true
        precondition(cfg.shouldRunWatchdog)
        cfg.watchdogEnabled = nil
        precondition(!cfg.shouldRunWatchdog)
    }

    private static func testPhysicalDisplayRestoreFallback() {
        // 1. 多屏整批成功：只提交一次事务。
        var counts: [CGDirectDisplayID: Int] = [:]
        var transactions = 0
        var calls: [[CGDirectDisplayID]] = []
        let batchOK = PhysicalDisplays.restore(
            ids: [6, 3],
            reason: "test-batch-ok",
            invalidAttemptCounts: &counts,
            apply: { body in
                transactions += 1
                calls.append([])
                return body(nil)
            },
            setEnabled: { _, id, enabled in
                precondition(enabled)
                calls[calls.count - 1].append(id)
                return .success
            }
        )
        precondition(batchOK.error == .success && batchOK.restored == [3, 6] && batchOK.remaining.isEmpty && batchOK.pruned.isEmpty)
        precondition(transactions == 1 && calls == [[3, 6]])

        // 2. 一块正常屏 [3] + 一块失效屏 [6]（1001）：
        // 整批失败后必须降级为逐屏恢复，第 1 次就恢复 [3]；[6] 在连续 3 次 1001 后剔除。
        counts = [:]
        transactions = 0
        var currentIDs: [CGDirectDisplayID] = [3, 6]
        let first = PhysicalDisplays.restore(
            ids: currentIDs,
            reason: "test-partial-1001",
            invalidAttemptCounts: &counts,
            apply: { body in
                transactions += 1
                return body(nil)
            },
            setEnabled: { _, id, enabled in
                precondition(enabled)
                return id == 6 ? .illegalArgument : .success
            }
        )
        precondition(first.error == .illegalArgument && first.restored == [3] && first.remaining == [6] && first.pruned.isEmpty)
        precondition(transactions == 3)
        currentIDs = first.remaining
        let second = PhysicalDisplays.restore(
            ids: currentIDs,
            reason: "test-partial-1001",
            invalidAttemptCounts: &counts,
            apply: { body in body(nil) },
            setEnabled: { _, id, _ in id == 6 ? .illegalArgument : .success }
        )
        precondition(second.error == .illegalArgument && second.remaining == [6] && second.pruned.isEmpty)
        let third = PhysicalDisplays.restore(
            ids: second.remaining,
            reason: "test-partial-1001",
            invalidAttemptCounts: &counts,
            apply: { body in body(nil) },
            setEnabled: { _, id, _ in id == 6 ? .illegalArgument : .success }
        )
        precondition(third.error == .success && third.remaining.isEmpty && third.pruned == [6])
        precondition(counts.isEmpty)

        // 3. 提交阶段（commit）返回 1001 时也必须降级为逐屏恢复。
        counts = [:]
        var commitCall = 0
        let commitFallback = PhysicalDisplays.restore(
            ids: [3, 6],
            reason: "test-commit-1001",
            invalidAttemptCounts: &counts,
            apply: { body in
                commitCall += 1
                let err = body(nil)
                if err != .success { return err }
                // 第一次（整批）与第三次（单屏 6）在 commit 阶段返回 1001。
                return (commitCall == 1 || commitCall == 3) ? .illegalArgument : .success
            },
            setEnabled: { _, _, _ in .success }
        )
        precondition(commitFallback.error == .illegalArgument && commitFallback.restored == [3] && commitFallback.remaining == [6])

        // 4. 整批超时（1014）时立即返回，不追加逐屏事务。
        counts = [:]
        transactions = 0
        let batchTimeout = PhysicalDisplays.restore(
            ids: [3, 6],
            reason: "test-batch-timeout",
            invalidAttemptCounts: &counts,
            apply: { _ in
                transactions += 1
                return CGError(rawValue: 1014)!
            },
            setEnabled: { _, _, _ in .success }
        )
        precondition(batchTimeout.error.rawValue == 1014 && batchTimeout.remaining == [3, 6] && batchTimeout.restored.isEmpty)
        precondition(transactions == 1)

        // 5. 逐屏恢复中途遇到超时（1014）：保留已成功的 [3]，把 [6, 7] 留在待恢复列表并立即停止。
        counts = [:]
        var attempted: [CGDirectDisplayID] = []
        var midCall = 0
        let midTimeout = PhysicalDisplays.restore(
            ids: [3, 6, 7],
            reason: "test-mid-timeout",
            invalidAttemptCounts: &counts,
            apply: { body in
                midCall += 1
                // 第 1 次整批提交返回非超时错误，迫使降级为逐屏恢复。
                if midCall == 1 { return .illegalArgument }
                return body(nil)
            },
            setEnabled: { _, id, _ in
                attempted.append(id)
                if id == 6 { return CGError(rawValue: 1014)! }
                return .success
            }
        )
        precondition(midTimeout.error.rawValue == 1014 && midTimeout.restored == [3] && midTimeout.remaining == [6, 7])
        precondition(attempted == [3, 6])

        // 6. 混合错误：[3] 连续 3 次 1001 被剔除，[6] 返回普通失败（failure）必须继续保留等待重试。
        counts = [:]
        var mixedIDs: [CGDirectDisplayID] = [3, 6]
        for attempt in 1...3 {
            let outcome = PhysicalDisplays.restore(
                ids: mixedIDs,
                reason: "test-mixed",
                invalidAttemptCounts: &counts,
                apply: { body in body(nil) },
                setEnabled: { _, id, _ in id == 3 ? .illegalArgument : .failure }
            )
            precondition(outcome.error == .failure)
            if attempt < 3 {
                precondition(outcome.remaining == [3, 6] && outcome.pruned.isEmpty)
            } else {
                precondition(outcome.remaining == [6] && outcome.pruned == [3])
            }
            mixedIDs = outcome.remaining
        }
    }

    private static func testLegacyConfigMigration() {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("kuuu-migration-\(UUID().uuidString)", isDirectory: true)
        let legacy = root.appendingPathComponent("UUDisplay", isDirectory: true)
        let target = root.appendingPathComponent("KuUuDisplay", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        try! fm.createDirectory(at: legacy, withIntermediateDirectories: true)
        try! Data("{\"paused\":true}".utf8).write(to: legacy.appendingPathComponent("config.json"))
        try! Data("[1,2]".utf8).write(to: legacy.appendingPathComponent("display-identities.json"))
        try! Data("123".utf8).write(to: legacy.appendingPathComponent("heartbeat-app"))

        // 首次迁移应复制持久文件，跳过临时心跳文件，并保留旧目录。
        ConfigStore.migrateLegacyDirectoryIfNeeded(from: legacy, to: target)
        precondition(fm.fileExists(atPath: target.appendingPathComponent("config.json").path))
        precondition(fm.fileExists(atPath: target.appendingPathComponent("display-identities.json").path))
        precondition(!fm.fileExists(atPath: target.appendingPathComponent("heartbeat-app").path))
        precondition(fm.fileExists(atPath: legacy.appendingPathComponent("config.json").path))

        // 目标文件已存在时不应被旧数据覆盖。
        try! Data("{\"paused\":false}".utf8).write(to: target.appendingPathComponent("config.json"))
        ConfigStore.migrateLegacyDirectoryIfNeeded(from: legacy, to: target)
        let content = try! String(contentsOf: target.appendingPathComponent("config.json"), encoding: .utf8)
        precondition(content == "{\"paused\":false}")
    }
}
