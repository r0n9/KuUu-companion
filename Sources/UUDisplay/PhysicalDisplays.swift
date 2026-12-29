// 远程期间禁用物理屏（CGSConfigureDisplayEnabled 私有 API）及其兜底恢复
// 实测（macOS 27）：
//   - 禁用不受 .forAppOnly 约束，进程退出后不会自动恢复，必须由别的进程重新启用
//   - 被禁用的屏会从 CGGetOnlineDisplayList 中消失，所以禁用前必须先把 ID 写盘
//   - 物理屏全禁用且虚拟屏也移除时，系统会生成一块 1920×1080 占位屏；按 ID 重新启用即可恢复
import CoreGraphics
import Foundation

/// 同步执行一次显示器配置事务。GUI 进程中不可在主线程调用（会与自身重配置通知死锁）
@discardableResult
func applyDisplayConfig(_ body: (CGDisplayConfigRef?) -> CGError) -> CGError {
    var cfg: CGDisplayConfigRef?
    let begin = CGBeginDisplayConfiguration(&cfg)
    guard begin == .success else { return begin }
    let configure = body(cfg)
    guard configure == .success else {
        CGCancelDisplayConfiguration(cfg)
        return configure
    }
    let err = CGCompleteDisplayConfiguration(cfg, .forSession)
    if err != .success { CGCancelDisplayConfiguration(cfg) }
    return err
}

enum PhysicalDisplays {
    private typealias EnableFn = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
    private static let setEnabled: EnableFn? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSConfigureDisplayEnabled")
        .map { unsafeBitCast($0, to: EnableFn.self) }

    static var available: Bool { setEnabled != nil }

    /// 已被禁用、待恢复的物理屏记录
    static let markerURL = ConfigStore.dir.appendingPathComponent("disabled-displays.json")

    static var pending: [CGDirectDisplayID]? {
        guard let data = try? Data(contentsOf: markerURL),
              let ids = try? JSONDecoder().decode([CGDirectDisplayID].self, from: data), !ids.isEmpty else { return nil }
        return ids
    }

    static let maxInvalidAttempts = 3
    private static let stateLock = NSLock()
    private static var invalidAttempts: [CGDirectDisplayID: Int] = [:]

    /// 先记账再禁用。须在后台队列调用
    static func disable(_ ids: [CGDirectDisplayID]) -> CGError {
        guard let setEnabled, !ids.isEmpty else { return .failure }
        stateLock.lock()
        for id in ids { invalidAttempts[id] = nil }
        stateLock.unlock()
        let merged = Array(Set((pending ?? []) + ids)).sorted()
        guard (try? JSONEncoder().encode(merged).write(to: markerURL, options: .atomic)) != nil else {
            Log.info("❌ 无法写入物理屏记录，放弃禁用")
            return .failure
        }
        return applyDisplayConfig { cfg in
            for id in ids {
                let error = setEnabled(cfg, id, false)
                if error != .success { return error }
            }
            return .success
        }
    }

    static func isTimeoutError(_ err: CGError) -> Bool {
        err == .cannotComplete || err.rawValue == 1014
    }

    struct RestoreOutcome {
        let error: CGError
        let restored: [CGDirectDisplayID]
        let remaining: [CGDirectDisplayID]
        let pruned: [CGDirectDisplayID]
    }

    /// 供生产逻辑与单元测试共用的恢复核心：多屏先尝试单事务整批恢复；
    /// 非超时失败时降级为逐屏独立事务，避免单个失效 ID（CGError=1001）回滚整批而锁死正常物理屏。
    static func restore(
        ids rawIDs: [CGDirectDisplayID],
        reason: String,
        maxInvalidAttempts: Int = maxInvalidAttempts,
        invalidAttemptCounts: inout [CGDirectDisplayID: Int],
        apply: ((CGDisplayConfigRef?) -> CGError) -> CGError,
        setEnabled: @escaping (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
    ) -> RestoreOutcome {
        let ids = Array(Set(rawIDs)).sorted()
        guard !ids.isEmpty else {
            return RestoreOutcome(error: .success, restored: [], remaining: [], pruned: [])
        }

        if ids.count > 1 {
            let batchErr = apply { cfg in
                for id in ids {
                    let error = setEnabled(cfg, id, true)
                    if error != .success { return error }
                }
                return .success
            }
            if batchErr == .success {
                for id in ids { invalidAttemptCounts[id] = nil }
                return RestoreOutcome(error: .success, restored: ids, remaining: [], pruned: [])
            }
            if isTimeoutError(batchErr) {
                return RestoreOutcome(error: batchErr, restored: [], remaining: ids, pruned: [])
            }
        }

        var restored: [CGDirectDisplayID] = []
        var remaining: [CGDirectDisplayID] = []
        var pruned: [CGDirectDisplayID] = []
        var lastError: CGError = .success

        for (index, id) in ids.enumerated() {
            let err = apply { setEnabled($0, id, true) }
            if err == .success {
                invalidAttemptCounts[id] = nil
                restored.append(id)
                continue
            }
            if isTimeoutError(err) {
                remaining.append(contentsOf: ids[index...])
                return RestoreOutcome(error: err, restored: restored, remaining: remaining, pruned: pruned)
            }
            if err == .illegalArgument {
                let count = (invalidAttemptCounts[id] ?? 0) + 1
                if count >= maxInvalidAttempts {
                    invalidAttemptCounts[id] = nil
                    pruned.append(id)
                } else {
                    invalidAttemptCounts[id] = count
                    remaining.append(id)
                    lastError = err
                }
            } else {
                invalidAttemptCounts[id] = nil
                remaining.append(id)
                lastError = err
            }
        }

        return RestoreOutcome(error: remaining.isEmpty ? .success : lastError,
                              restored: restored, remaining: remaining, pruned: pruned)
    }

    static func resetInvalidAttempts() {
        stateLock.lock()
        invalidAttempts.removeAll()
        stateLock.unlock()
    }

    /// 按记录重新启用物理屏；成功后删除记录，部分成功时仅保留尚未恢复的 ID。可在任意进程调用，重复调用无害
    @discardableResult
    static func restore(reason: String) -> CGError {
        guard let ids = pending else {
            resetInvalidAttempts()
            return .success
        }
        guard let setEnabled else { return .failure }
        let sortedIDs = Array(Set(ids)).sorted()
        let outcome: RestoreOutcome = {
            stateLock.lock()
            defer { stateLock.unlock() }
            return restore(
                ids: sortedIDs,
                reason: reason,
                invalidAttemptCounts: &invalidAttempts,
                apply: applyDisplayConfig,
                setEnabled: setEnabled
            )
        }()

        if outcome.remaining.isEmpty {
            try? FileManager.default.removeItem(at: markerURL)
        } else if outcome.remaining != sortedIDs {
            try? JSONEncoder().encode(outcome.remaining).write(to: markerURL, options: .atomic)
        }

        if !outcome.restored.isEmpty {
            Log.info("✅ 已恢复物理屏 \(outcome.restored)（\(reason)）")
        }
        if !outcome.pruned.isEmpty {
            Log.info("移除已失效的物理屏记录 \(outcome.pruned)（连续 \(maxInvalidAttempts) 次返回 CGError=1001）")
        }
        if outcome.error != .success {
            Log.info("⚠️ 恢复物理屏失败 CGError=\(outcome.error.rawValue)（\(reason)，待恢复 \(outcome.remaining)），稍后重试")
        }
        return outcome.error
    }
}
