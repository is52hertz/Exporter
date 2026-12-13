//
//  PerObjectAuthSequencer.swift
//  Exporter
//
//  逐对象授权（用药记录、验光处方）面板的串行调度。
//
//  背景：上一个系统面板回调时往往还在收起，立刻发下一个请求会被 UIKit 拒绝展示，
//  请求既不弹出也不回调。所以这里一次只发一个请求：发之前确认 App 前台、有窗口、
//  没有任何弹层；发出后若既没看到面板也没收到回调，就停下后续请求，并在那个请求
//  迟到回调之前拒绝再次进入，避免叠出重复面板。
//

#if canImport(HealthKit)
import Foundation
import HealthKit
import os

@MainActor
final class PerObjectAuthSequencer {
    nonisolated struct Timing: Sendable {
        var poll: Duration = .milliseconds(100)
        /// 等待“可展示”的最多轮询次数（默认约 5 秒）。
        var settlePolls = 50
        /// 连续多少次检查都可展示才算就绪。
        var settleConfirmations = 2
        /// 就绪后再留的收尾时间。
        var settleGrace: Duration = .milliseconds(200)
        /// 发出请求后、没有面板显示时等回调的最多轮询次数（默认约 2 秒；面板显示期间不计）。
        var appearPolls = 20
    }

    struct Target {
        let type: HKObjectType
        let name: String
    }

    enum Outcome: Equatable {
        /// 每个面板都回调了（用户允许、拒绝或取消都算，所以只代表流程结束）。
        case completed
        /// 上一次的请求还没回调，这次没有发任何请求。
        case busy
        /// 这些面板未能确认完成：没发出（窗口未就绪），或发出后迟迟没有回调，或回调报错。
        case unconfirmed([String])
        /// 设备不支持健康数据，什么都没发。
        case unavailable
    }

    private let request: (HKObjectType) async throws -> Void
    private let canPresent: () -> Bool
    private let isPresenting: () -> Bool
    private let timing: Timing
    private let logger = Logger(subsystem: "cn.Teethe.HealthExporter", category: "Authorization")

    /// 有一轮调度在进行，或有请求发出后还没回调（含迟到的）。
    private(set) var isBusy = false

    init(
        timing: Timing = Timing(),
        canPresent: @escaping () -> Bool,
        isPresenting: @escaping () -> Bool,
        request: @escaping (HKObjectType) async throws -> Void
    ) {
        self.timing = timing
        self.canPresent = canPresent
        self.isPresenting = isPresenting
        self.request = request
    }

    func run(_ targets: [Target]) async -> Outcome {
        guard !isBusy else { return .busy }
        isBusy = true
        var unconfirmed: [String] = []
        for (index, target) in targets.enumerated() {
            guard await waitUntilPresentable() else {
                logger.error("window not ready; skipped \(target.name, privacy: .public) and later sheets")
                isBusy = false
                return .unconfirmed(unconfirmed + targets[index...].map(\.name))
            }
            switch await issue(target) {
            case .finished:
                break
            case .failed:
                unconfirmed.append(target.name)
            case .stalled:
                // isBusy 保持为 true，直到这个请求迟到回调。
                logger.error("\(target.name, privacy: .public) sheet neither appeared nor called back; stopped")
                return .unconfirmed(unconfirmed + targets[index...].map(\.name))
            }
        }
        isBusy = false
        return unconfirmed.isEmpty ? .completed : .unconfirmed(unconfirmed)
    }

    // MARK: - 内部

    private enum IssueResult { case finished, failed, stalled }

    private final class Pending {
        var result: Bool?
        var onLateFinish: (() -> Void)?
    }

    private func waitUntilPresentable() async -> Bool {
        var confirmations = 0
        var polls = 0
        while polls < timing.settlePolls {
            confirmations = canPresent() ? confirmations + 1 : 0
            if confirmations >= timing.settleConfirmations {
                try? await Task.sleep(for: timing.settleGrace)
                return canPresent()
            }
            polls += 1
            try? await Task.sleep(for: timing.poll)
        }
        return false
    }

    private func issue(_ target: Target) async -> IssueResult {
        let pending = Pending()
        let request = self.request
        let logger = self.logger
        let name = target.name
        let type = target.type
        let task = Task { @MainActor () -> Bool in
            var ok = true
            do {
                try await request(type)
            } catch let error as HKError where error.code == .errorUserCanceled {
                // 用户关掉面板：正常结束。
            } catch {
                // 只记阶段与错误域 / 错误码，不公开记录系统错误描述。
                let nsError = error as NSError
                logger.error("\(name, privacy: .public) per-object authorization failed: \(nsError.domain, privacy: .public) \(nsError.code, privacy: .public)")
                ok = false
            }
            pending.result = ok
            pending.onLateFinish?()
            return ok
        }
        // 系统面板显示期间不计时（用户可能停留很久，或中途切去设置再回来）；
        // 没有面板时累计等待，超过上限仍无回调就按卡住处理。
        var idlePolls = 0
        while pending.result == nil {
            if isPresenting() {
                idlePolls = 0
            } else {
                idlePolls += 1
                if idlePolls > timing.appearPolls {
                    // 主线程上检查和挂钩之间没有挂起点，回调不会在中间插进来。
                    pending.onLateFinish = { [weak self] in self?.isBusy = false }
                    return .stalled
                }
            }
            try? await Task.sleep(for: timing.poll)
        }
        return await task.value ? .finished : .failed
    }
}
#endif
