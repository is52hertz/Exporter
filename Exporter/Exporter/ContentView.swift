//
//  ContentView.swift
//  Exporter
//
//  主界面：授权 → 选择模式与指标 → 读取并预览 / 发送。
//  采用原生 SwiftUI 组件，自动获得 iOS 26 Liquid Glass 外观。
//

import SwiftUI
import UIKit

struct ContentView: View {
    @Bindable var model: ExportModel
    @State private var showSettings = false
    @State private var expandedCategories: Set<HealthCategory> = []
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AccessibilityFocusState private var confirmTitleFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                authSection
                modeSection
                metricsSection
                actionSection
            }
            .navigationTitle("健康数据导出")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        // 启动时钥匙串不可读或仍在读取的话，打开设置前再读一次（在后台），免得显示空白地址。
                        Task {
                            await model.settings.reloadEndpointRecordIfNeeded()
                            showSettings = true
                        }
                    } label: {
                        Label("设置", systemImage: "gearshape")
                    }
                }
            }
            .task {
                await model.refreshAuthorizationState()
            }
            // 只禁用主界面本身。放在 sheet / alert 之前：sheet 会继承这里的环境，
            // 发送失败时预览里的提示框会停在「好」不可点（禁用状态在提示弹出时就定下了）。
            .disabled(model.isWorking)
            .sheet(isPresented: $showSettings) {
                SettingsView(settings: model.settings)
            }
            .sheet(isPresented: $model.showPreview) {
                JSONPreviewView(model: model)
            }
            .alert("出错了", isPresented: errorPresented) {
                Button("好", role: .cancel) {}
            } message: {
                Text(model.errorMessage ?? "")
            }
            .alert("管理健康权限", isPresented: $model.showAuthSettingsAlert) {
                Button("选择用药记录和验光处方") {
                    Task { await model.requestPerObjectAuthorizationAgain() }
                }
                Button("去设置") { model.openSystemSettings() }
                Button("好", role: .cancel) {}
            } message: {
                Text("健康数据的授权面板只能由系统首次弹出，如需更改，请在「设置 → 隐私与安全性 → 健康」或「健康 App → 共享」中调整。用药记录和验光处方可以随时在这里重新选择。")
            }
            .overlay {
                if model.isReading {
                    readingOverlay
                } else if model.isWorking {
                    ProgressView().controlSize(.large)
                }
            }
        }
        // 确认层显示时，底层（含导航栏）对读屏隐藏，焦点只在确认层里。
        .accessibilityHidden(model.confirm != nil)
        // 确认层盖在整个导航栈之上，导航栏按钮也点不到。
        .overlay {
            confirmOverlay
        }
        // 挂在常驻视图上（不随确认层挂载）：条数从无到有时播报一次，包括确认层出现的第一帧就已有条数
        // （估算很快返回、读后兜底）。排队播报，不打断焦点落到标题时的朗读。
        .onChange(of: model.confirm?.estimatedCount) { old, _ in
            guard let text = ExportModel.estimateAnnouncement(previousCount: old, confirm: model.confirm) else { return }
            let queued = NSAttributedString(string: text,
                                            attributes: [.accessibilitySpeechQueueAnnouncement: true])
            UIAccessibility.post(notification: .announcement, argument: queued)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                model.noteEnteredBackground()
            case .active:
                // 例如从系统设置改完权限回来：刷新授权状态和展开中的指标，迟到的旧结果会被丢弃。
                Task { await model.returnedToForeground(visible: expandedCategories) }
            default:
                break
            }
        }
    }

    // MARK: Sections

    private var authSection: some View {
        Section {
            Button {
                model.handleAuthorizationTap()
            } label: {
                Label(model.authorizationDetermined ? "健康权限已设置（点此管理）" : "请求健康数据授权",
                      systemImage: "heart.text.square")
            }
            .disabled(model.isAuthorizing)
        } footer: {
            Text("仅读取你授权的数据。HealthKit 不会告知 App 你“拒绝”了哪些项；下方各指标显示的是探测到的最近数据。")
        }
        .alert("将弹出 3 个授权面板", isPresented: $model.showAuthFlowNotice) {
            Button("开始授权") {
                Task { await model.proceedAuthorization() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("系统会依次弹出 3 个授权请求：① 健康与健身数据（项目较多，可用顶部“全部打开”）；② 用药记录（按药物授权）；③ 验光处方。请逐一确认。")
        }
    }

    private var modeSection: some View {
        Section {
            Picker("模式", selection: modeBinding) {
                ForEach(SyncMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            if model.settings.mode == .range {
                DatePicker("开始", selection: rangeStartBinding,
                           in: ...model.settings.rangeEnd, displayedComponents: [.date, .hourAndMinute])
                DatePicker("结束", selection: rangeEndBinding,
                           in: model.settings.rangeStart..., displayedComponents: [.date, .hourAndMinute])
            }
        } header: {
            Text("时间范围")
        } footer: {
            if model.settings.mode == .incremental {
                Text(incrementalSyncText)
            }
        }
    }

    private var metricsSection: some View {
        Section {
            ForEach(HealthCategory.allCases) { category in
                DisclosureGroup(isExpanded: expansionBinding(for: category)) {
                    ForEach(metrics(in: category)) { metric in
                        Toggle(isOn: binding(for: metric)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(metric.displayName)
                                Text(subtitle(for: metric))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } label: {
                    categoryRow(category)
                }
            }
        } header: {
            HStack {
                Text("数据指标")
                Spacer()
                Button(allSelected ? "全不选" : "全选") {
                    setAll(selected: !allSelected)
                }
                .font(.footnote)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("已选 \(model.settings.selectedMetrics.count) / \(HealthMetric.registered.count) 项。展开分类可查看各指标的最近数据。")
                // 主页选择与后台推送共用，开启推送时提示。
                if model.settings.backgroundPushEnabled {
                    Text("这里的选择也决定后台推送发送哪些数据。")
                        .accessibilityIdentifier("metrics-push-scope-note")
                } else if model.settings.backgroundPushNeedsReview {
                    Text("后台推送已暂停：无法确认之前保存的指标选择。核对这里的选择后，可在设置中重新开启推送。")
                }
            }
        }
    }

    /// 分类行：图标 + 名称 + 已选计数 + 组全选开关。
    private func categoryRow(_ category: HealthCategory) -> some View {
        let metrics = metrics(in: category)
        let selectedCount = metrics.count { model.settings.selectedMetrics.contains($0) }
        return Toggle(isOn: categoryBinding(for: category)) {
            Label {
                HStack {
                    Text(category.displayName)
                    Spacer()
                    Text("\(selectedCount)/\(metrics.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            } icon: {
                Image(systemName: category.systemImage)
            }
        }
    }

    private var actionSection: some View {
        Section {
            Button {
                model.startExport()
            } label: {
                Label("读取并预览 JSON", systemImage: "doc.text.magnifyingglass")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .disabled(!model.canRead)

            if let kept = model.visibleRecoverableExport() {
                recoverableExportRow(kept)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let status = model.statusMessage {
                    Text(status)
                }
                if model.settings.backgroundPushEnabled, model.settings.backgroundReadStatus.needsAttention {
                    backgroundReadNotice(model.settings.backgroundReadStatus)
                }
                if let attempt = model.settings.lastSendAttempt {
                    lastSendAttempt(attempt)
                } else if let receipt = model.settings.lastSendReceipt {
                    sendSummary(date: receipt.confirmedAt, origin: receipt.origin,
                                symbol: "checkmark.circle.fill", color: .green) {
                        switch receipt.destination {
                        case .primary: Text("已送达 · 主地址 · \(receipt.host)")
                        case .backup: Text("已送达 · 备用地址 · \(receipt.host)")
                        }
                    }
                }
            }
        }
    }

    /// 发送没有成功、限时保留的文件：点按只重新打开预览，是否再发由用户在预览里决定。
    private func recoverableExportRow(_ kept: RecoverableExport) -> some View {
        Button {
            Task { await model.reopenRecoverableExport() }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                // 只要这份文件曾经结果未确认，就一直按「未确认送达」提醒（不被之后的明确失败覆盖）：
                // 接收端可能已经收到，不能说成「失败」，免得用户误以为没发出而重发。
                Label(RecoveryCopy.homeTitle(kept), systemImage: "doc.badge.clock")
                Group {
                    Text(verbatim: RecoveryCopy.homeSubtitle(kept))
                    Text(verbatim: RecoveryCopy.keptUntil(Self.sendDateFormatter.string(from: kept.expiresAt)))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("home.recoverableExport")
    }

    /// 后台读取状态：与发送结果分开显示，读不出时进度保留、之后自动重试。
    private func backgroundReadNotice(_ status: BackgroundReadStatus) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                switch status.unreadable {
                case .all?:
                    Text("后台暂时无法读取健康数据，解锁后会重试。")
                case .partial(let count)?:
                    Text("后台暂时无法读取其中 \(count) 项健康数据，之后会自动重试。")
                case .interrupted?:
                    Text("后台读取健康数据超时，之后会自动重试。")
                case nil:
                    Text("后台暂时无法订阅健康数据更新，解锁或重新打开应用后会重试。")
                }
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
            }
            if let date = status.lastSuccessfulRead {
                Text("上次成功读取 · \(Self.sendDateFormatter.string(from: date))")
            } else {
                Text("后台尚未成功读取过健康数据")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("background-read-status")
    }

    @ViewBuilder
    private func lastSendAttempt(_ attempt: SendAttempt) -> some View {
        switch attempt.outcome {
        case .success(let count, let destination):
            let host = attempt.confirmedHost(from: model.settings.lastSendReceipt)
            sendSummary(date: attempt.date, origin: attempt.origin, symbol: "checkmark.circle.fill", color: .green) {
                switch (destination, host) {
                case (.primary, let host?): Text("已发送 \(count) 条样本 · 主地址 · \(host)")
                case (.backup, let host?): Text("已发送 \(count) 条样本 · 备用地址 · \(host)")
                case (.primary, nil): Text("已发送 \(count) 条样本 · 主地址")
                case (.backup, nil): Text("已发送 \(count) 条样本 · 备用地址")
                }
            }
        case .splitSuccess(let primary, let backup):
            sendSummary(date: attempt.date, origin: attempt.origin, symbol: "checkmark.circle.fill", color: .green) {
                Text("已发送 \(primary + backup) 条样本 · 主地址 \(primary) 条 · 备用地址 \(backup) 条")
            }
        case .deliveryUnconfirmed:
            sendSummary(date: attempt.date, origin: attempt.origin, symbol: "questionmark.circle.fill", color: .orange) {
                if attempt.reason == .secureConnection {
                    Text("发送结果未确认 · 安全连接或证书错误 · 再发可能重复")
                } else {
                    Text("发送结果未确认 · 再发可能重复")
                }
            }
        case .failure(let code):
            sendSummary(date: attempt.date, origin: attempt.origin, symbol: "exclamationmark.triangle.fill", color: .red) {
                if let code {
                    Text("发送失败 · 服务器返回 \(code)")
                } else if attempt.reason == .secureConnection {
                    Text("发送失败 · 安全连接或证书错误")
                } else {
                    Text("发送失败")
                }
            }
        }
    }

    private func sendSummary<Details: View>(date: Date?, origin: SendReceipt.Origin?, symbol: String, color: Color,
                                            @ViewBuilder details: () -> Details) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                if let date {
                    let time = Self.sendDateFormatter.string(from: date)
                    if origin == .background {
                        Text("上次发送 · \(time) · 后台")
                    } else {
                        Text("上次发送 · \(time)")
                    }
                } else {
                    Text("上次发送")
                }
            } icon: {
                Image(systemName: symbol)
                    .foregroundStyle(color)
                    .accessibilityHidden(true)
            }
            details()
                .foregroundStyle(.secondary)
        }
        .font(.footnote)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("home.lastSendReceipt")
    }

    private static let sendDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    // MARK: 读取中（可取消）

    private var readingOverlay: some View {
        VStack(spacing: 16) {
            ProgressView().controlSize(.large)
            Text("正在读取健康数据…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button(role: .cancel) {
                model.cancelReading()
            } label: {
                Text("取消").frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
        }
        .padding(24)
        .frame(maxWidth: 240)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
    }

    // MARK: 大导出确认弹层

    /// 自绘而非系统 alert：条数是弹出后异步填入的，alert 弹出后文案不能再更新。
    /// 大字号或横屏放不下时卡片可滚动；对读屏是模态（底层已隐藏），双指擦除（escape）等同「取消」。
    @ViewBuilder
    private var confirmOverlay: some View {
        if let confirm = model.confirm {
            ZStack {
                Color.black.opacity(0.3)
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
                GeometryReader { proxy in
                    ScrollView {
                        confirmCard(confirm)
                            .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape) { model.confirmCancel() }
            .onAppear { confirmTitleFocused = true }
        }
    }

    private func confirmCard(_ confirm: ExportModel.LargeExportConfirm) -> some View {
        VStack(spacing: 16) {
            Text("数据较多")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($confirmTitleFocused)
            Text(confirm.spanText)
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)

            if let count = confirm.estimatedCount {
                Group {
                    if confirm.estimateIsLowerBound {
                        Text("至少 \(count) 条样本")
                    } else {
                        Text("约 \(count) 条样本")
                    }
                }
                .font(.subheadline.weight(.medium))
                .contentTransition(.numericText())
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("估算中…").foregroundStyle(.secondary)
                }
                .font(.subheadline)
            }

            VStack(spacing: 10) {
                Button {
                    model.confirmContinueAll()
                } label: {
                    Text("继续全部").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(confirm.estimatedCount == nil)

                Button {
                    model.confirmRecentOnly()
                } label: {
                    Text("仅最近 \(confirm.recentDays) 天").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)

                Button(role: .cancel) {
                    model.confirmCancel()
                } label: {
                    Text("取消").frame(maxWidth: .infinity)
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.top, 4)
        }
        .padding(24)
        // 辅助字号下放宽卡片，免得每行只剩几个字。
        .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? 560 : 320)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
        .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 16 : 40)
        .padding(.vertical, 24)
    }

    // MARK: Helpers

    private func metrics(in category: HealthCategory) -> [HealthMetric] {
        HealthMetric.registered.filter { $0.category == category }
    }

    private var allSelected: Bool {
        model.settings.selectedMetrics.count == HealthMetric.registered.count
    }

    private func setAll(selected: Bool) {
        model.settings.selectedMetrics = selected ? Set(HealthMetric.registered) : []
    }

    /// 展开状态绑定：首次展开时触发该分类的懒探测。
    private func expansionBinding(for category: HealthCategory) -> Binding<Bool> {
        Binding(
            get: { expandedCategories.contains(category) },
            set: { expanded in
                if expanded {
                    expandedCategories.insert(category)
                    Task { await model.probeCategory(category) }
                } else {
                    expandedCategories.remove(category)
                }
            }
        )
    }

    /// 组全选绑定：开 = 全选该分类，关 = 清空该分类。
    private func categoryBinding(for category: HealthCategory) -> Binding<Bool> {
        let metrics = metrics(in: category)
        return Binding(
            get: { metrics.allSatisfy { model.settings.selectedMetrics.contains($0) } },
            set: { isOn in
                if isOn { model.settings.selectedMetrics.formUnion(metrics) }
                else { model.settings.selectedMetrics.subtract(metrics) }
            }
        )
    }

    private func binding(for metric: HealthMetric) -> Binding<Bool> {
        Binding(
            get: { model.settings.selectedMetrics.contains(metric) },
            set: { isOn in
                if isOn { model.settings.selectedMetrics.insert(metric) }
                else { model.settings.selectedMetrics.remove(metric) }
            }
        )
    }

    private func subtitle(for metric: HealthMetric) -> String {
        switch model.probeDisplay(for: metric) {
        case .loading: return "探测中…"
        case .latest(let date): return "最近 " + date.formatted(.relative(presentation: .named))
        case .empty: return "无数据或未授权"
        case .failed: return "未能读取"
        }
    }

    private var incrementalSyncText: String {
        if let date = model.settings.lastSyncDate {
            // 手动增量在文件写成时推进：这是「已导出」，不代表已送达接收端。
            return "上次导出：" + date.formatted(date: .abbreviated, time: .shortened)
        } else {
            return "尚未导出过（将导出全部历史）"
        }
    }

    private var modeBinding: Binding<SyncMode> {
        Binding(get: { model.settings.mode }, set: { model.settings.mode = $0 })
    }

    private var rangeStartBinding: Binding<Date> {
        Binding(get: { model.settings.rangeStart }, set: { model.settings.rangeStart = $0 })
    }

    private var rangeEndBinding: Binding<Date> {
        Binding(get: { model.settings.rangeEnd }, set: { model.settings.rangeEnd = $0 })
    }

    private var errorPresented: Binding<Bool> {
        Binding(
            get: { !model.showPreview && model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )
    }
}

#Preview {
    ContentView(model: ExportModel())
}
