import Foundation
import SwiftUI

struct StatusMenuView: View {
    @EnvironmentObject private var appState: AppState

    /// 打开设置窗口。
    ///
    /// 以前这里是 `NSApp.sendAction("showSettingsWindow:")`：那条路在 macOS 26 上已经
    /// 没人接，静默失败（见 `SettingsWindowController` 的注释）。现在由外面把「开窗口」
    /// 这件事传进来，这个视图不关心窗口是谁的。
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Token Health")
                        .font(.headline)
                    TimelineView(.periodic(from: Date(), by: 30)) { timeline in
                        Text(summaryText(now: timeline.date))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button {
                    Task {
                        await appState.refreshAll()
                    }
                } label: {
                    Image(systemName: appState.isRefreshing ? "arrow.triangle.2.circlepath.circle" : "arrow.clockwise.circle")
                }
                .buttonStyle(.borderless)
                .help("Refresh")

                Button {
                    openSettings()
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .help("Settings")
            }

            if appState.configs.isEmpty {
                EmptyStateView()
            } else {
                VStack(spacing: 10) {
                    ForEach(appState.configs.filter(\.isEnabled)) { config in
                        UsageCard(config: config, snapshot: appState.snapshots[config.id])
                    }
                }
            }

            Divider()

            HStack {
                Button("Add Provider") {
                    appState.settingsSelectedID = appState.addConfig()
                    openSettings()
                }

                Spacer()

                Button("Quit") {
                    NSApp.terminate(nil)
                }
            }
        }
        .padding(16)
    }

    private func summaryText(now: Date) -> String {
        StatusMenuSummary.text(
            configs: appState.configs,
            snapshots: appState.snapshots,
            isRefreshing: appState.isRefreshing,
            lastRefreshAt: appState.lastRefreshAt,
            now: now
        )
    }
}

enum StatusMenuSummary {
    static func text(
        configs: [ServiceConfig],
        snapshots: [UUID: ProviderUsageSnapshot],
        isRefreshing: Bool,
        lastRefreshAt: Date? = nil,
        now: Date = Date()
    ) -> String {
        guard !configs.isEmpty else {
            return "No plans"
        }
        if isRefreshing {
            return "Refreshing"
        }

        let enabledConfigs = configs.filter(\.isEnabled)
        guard !enabledConfigs.isEmpty else {
            return "No enabled plans"
        }
        let ready = enabledConfigs.filter { config in
            snapshots[config.id]?.state == .ready
        }.count
        let summary = "\(ready)/\(enabledConfigs.count) updated"
        guard let lastRefreshAt else {
            return summary
        }
        return "\(summary) · \(relativeAge(from: lastRefreshAt, now: now))"
    }

    /// Compact age for the refresh timestamp: `just now`, `3m ago`, `2h ago`, `5d ago`.
    static func relativeAge(from date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 {
            return "just now"
        }
        let minutes = seconds / 60
        if minutes < 60 {
            return "\(minutes)m ago"
        }
        let hours = minutes / 60
        if hours < 24 {
            return "\(hours)h ago"
        }
        return "\(hours / 24)d ago"
    }
}

private struct EmptyStateView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No plans configured")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("Add a provider to start tracking usage.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }
}

private struct UsageCard: View {
    let config: ServiceConfig
    let snapshot: ProviderUsageSnapshot?
    @EnvironmentObject private var appState: AppState
    @State private var isExpanded = false
    @State private var showsDetails = false
    @State private var revealsSensitiveAmounts = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(config.displayName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(statusText)
                    .font(.caption2)
                    .foregroundStyle(statusColor)

                Button {
                    appState.setPinned(config.id, !isPinned)
                } label: {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                        .font(.caption)
                        .foregroundStyle(isPinned ? Color.accentColor : Color.secondary)
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.borderless)
                .help(isPinned ? "Unpin from the menu bar" : "Pin to the menu bar")

                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isExpanded.toggle()
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.borderless)
                .help(isExpanded ? "Collapse provider" : "Expand provider")
            }

            if isExpanded {
                expandedContent
            } else {
                collapsedContent
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private var expandedContent: some View {
        if let snapshot, snapshot.state == .ready {
            ForEach(primaryUsages(from: snapshot.usages)) { usage in
                UsageLine(
                    usage: usage,
                    isSensitiveAmount: isSensitiveAmount(usage),
                    revealsSensitiveAmount: $revealsSensitiveAmounts
                )
            }

            let details = detailUsages(from: snapshot.usages)
            if !details.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showsDetails.toggle()
                    }
                } label: {
                    Label(showsDetails ? "Hide details" : "Show details", systemImage: showsDetails ? "chevron.up" : "chevron.down")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help(showsDetails ? "Hide usage details" : "Show usage details")

                if showsDetails {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(details) { usage in
                            UsageLine(
                                usage: usage,
                                isSensitiveAmount: isSensitiveAmount(usage),
                                revealsSensitiveAmount: $revealsSensitiveAmounts
                            )
                        }
                    }
                }
            }
        } else {
            Text(snapshot?.statusMessage ?? "Waiting for refresh")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var collapsedContent: some View {
        if let snapshot, snapshot.state == .ready {
            let usages = compactUsages(from: snapshot.usages)
            if usages.isEmpty {
                Text(snapshot.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                compactMetricsLayout(usages)
            }
        } else {
            Text(snapshot?.statusMessage ?? "Waiting for refresh")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// 一条额度一行放不下时折成两列：Google AI 按模型组分列（左列 Gemini、右列 Claude & GPT，
    /// 同组 5h 在上、Week 在下），与菜单栏的两列排布保持一致，同时每列标签不会被截断。
    @ViewBuilder
    private func compactMetricsLayout(_ usages: [TokenUsage]) -> some View {
        if config.providerKind == .googleAI {
            let groupColumns = googleAIGroupColumns(usages)
            LazyVGrid(
                columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                alignment: .leading,
                spacing: 10
            ) {
                ForEach(Array(groupColumns.enumerated()), id: \.offset) { _, columnUsages in
                    VStack(alignment: .leading, spacing: 8) {
                        compactMetricCells(columnUsages)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else {
            HStack(alignment: .top, spacing: 10) {
                compactMetricCells(usages)
            }
        }
    }

    private func googleAIGroupColumns(_ usages: [TokenUsage]) -> [[TokenUsage]] {
        var columns: [[TokenUsage]] = []
        var columnIndexByGroup: [String: Int] = [:]
        for usage in usages {
            let group = GoogleAIQuotaSummary.groupTitle(inLabel: usage.label ?? usage.window.title)
            if let index = columnIndexByGroup[group] {
                columns[index].append(usage)
            } else {
                columnIndexByGroup[group] = columns.count
                columns.append([usage])
            }
        }
        return columns
    }

    @ViewBuilder
    private func compactMetricCells(_ usages: [TokenUsage]) -> some View {
        ForEach(usages) { usage in
            CompactUsageMetric(
                usage: usage,
                labelOverride: [.codex, .cursor, .googleAI].contains(config.providerKind)
                    ? usage.label
                    : nil,
                isSensitiveAmount: isSensitiveAmount(usage),
                revealsSensitiveAmount: $revealsSensitiveAmounts
            )
            .frame(maxWidth: .infinity)
        }
    }

    private var statusText: String {
        guard let snapshot else {
            return "Pending"
        }
        switch snapshot.state {
        case .ready:
            return "OK"
        case .needsConfiguration:
            return "Config"
        case .unavailable:
            return "Unavailable"
        }
    }

    private var statusColor: Color {
        guard let snapshot else {
            return .secondary
        }
        return snapshot.state == .ready ? .green : .orange
    }

    private var isPinned: Bool {
        appState.isPinned(config.id)
    }

    private var subtitle: String {
        let providerTitle = snapshot?.providerTitle ?? config.providerKind.title
        guard let planName = snapshot?.planName, !planName.isEmpty else {
            return providerTitle
        }
        return "\(providerTitle) · \(planName)"
    }

    private func primaryUsages(from usages: [TokenUsage]) -> [TokenUsage] {
        let selected = usages.filter { usage in
            switch usage.window {
            case .sevenDaysTokens:
                return UsageMetricSelection.isTokenTotal(usage)
            case .sevenDaysTools:
                return false
            case .balance, .tokenQuota:
                return true
            case .todayCost, .todayTokens, .todayRequests:
                return UsageMetricSelection.isTodayTotal(usage)
            case .fiveHours, .week, .month, .mcpMonth, .videoGift:
                return true
            }
        }
        return UsageMetricSelection.sorted(selected, kind: config.providerKind)
    }

    private func detailUsages(from usages: [TokenUsage]) -> [TokenUsage] {
        let selected = usages.filter { usage in
            switch usage.window {
            case .sevenDaysTokens:
                return !UsageMetricSelection.isTokenTotal(usage)
            case .sevenDaysTools:
                return true
            case .balance, .tokenQuota:
                return false
            case .todayCost, .todayTokens, .todayRequests:
                return !UsageMetricSelection.isTodayTotal(usage)
            case .fiveHours, .week, .month, .mcpMonth, .videoGift:
                return false
            }
        }
        return UsageMetricSelection.sorted(selected, kind: config.providerKind)
    }

    private func compactUsages(from usages: [TokenUsage]) -> [TokenUsage] {
        if config.providerKind == .deepSeek {
            let balances = UsageMetricSelection.sorted(
                usages.filter { $0.window == .balance },
                kind: config.providerKind
            )
            return Array(balances.prefix(1))
        }
        if config.providerKind == .codex {
            let accountQuota = UsageMetricSelection.sorted(
                usages.filter {
                    ($0.window == .fiveHours || $0.window == .week) && UsageMetricSelection.isAccountLevel($0)
                },
                kind: config.providerKind
            )
            if !accountQuota.isEmpty {
                return Array(accountQuota.prefix(2))
            }
        }
        if config.providerKind == .cursor {
            let monthlyPools = UsageMetricSelection.sorted(
                usages.filter { $0.window == .month },
                kind: config.providerKind
            )
            if !monthlyPools.isEmpty {
                return Array(monthlyPools.prefix(3))
            }
        }
        if config.providerKind == .googleAI {
            // 下面是通用的「取前两条」，而 Google AI 的四条横跨两个模型组 —— 截一半会把
            // Claude & GPT 整个藏掉，而它恰恰是这个订阅里最常被问到的那个额度。
            let rollingQuota = UsageMetricSelection.sorted(
                usages.filter { $0.window == .fiveHours || $0.window == .week },
                kind: config.providerKind
            )
            if !rollingQuota.isEmpty {
                return rollingQuota
            }
        }

        let rollingQuota = UsageMetricSelection.sorted(
            usages.filter { $0.window == .fiveHours || $0.window == .week },
            kind: config.providerKind
        )
        if !rollingQuota.isEmpty {
            return Array(rollingQuota.prefix(2))
        }

        return Array(primaryUsages(from: usages).prefix(2))
    }

    private func isSensitiveAmount(_ usage: TokenUsage) -> Bool {
        guard config.providerKind == .deepSeek else {
            return false
        }
        return usage.window == .balance || usage.window == .todayCost
    }
}

private struct CompactUsageMetric: View {
    let usage: TokenUsage
    let labelOverride: String?
    let isSensitiveAmount: Bool
    @Binding var revealsSensitiveAmount: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(labelText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    UsageAmountText(
                        usage: usage,
                        isSensitiveAmount: isSensitiveAmount,
                        revealsSensitiveAmount: revealsSensitiveAmount
                    )
                    .layoutPriority(1)

                    if isSensitiveAmount {
                        Button {
                            revealsSensitiveAmount.toggle()
                        } label: {
                            Image(systemName: revealsSensitiveAmount ? "eye.slash" : "eye")
                                .font(.caption)
                                .frame(width: 14, height: 14)
                        }
                        .buttonStyle(.borderless)
                        .help(revealsSensitiveAmount ? "Hide amount" : "Show amount")
                    }
                }
            }

            if let ratio = usage.ratio {
                ProgressView(value: ratio)
                    .tint(tint)
            }
        }
        .help(metricHelpText)
    }

    private var labelText: String {
        if let labelOverride, !labelOverride.isEmpty {
            return labelOverride
        }
        return switch usage.window {
        case .fiveHours:
            "5h"
        case .week:
            "Week"
        case .month:
            "Month"
        case .balance:
            "Balance"
        case .tokenQuota:
            "Usage"
        case .todayCost:
            "Today Cost"
        case .todayTokens:
            "Today Tokens"
        case .todayRequests:
            "Today Requests"
        case .mcpMonth:
            "MCP"
        case .videoGift:
            "Video"
        case .sevenDaysTokens:
            "7d Tokens"
        case .sevenDaysTools:
            "7d Tools"
        }
    }

    private var tint: Color {
        UsageAmountFormatter.tint(for: usage)
    }

    private var metricHelpText: String {
        let amount = amountHelpText
        guard let resetDate = usage.resetDate else {
            return amount
        }
        return "\(amount)\nResets \(resetDate.formatted(date: .abbreviated, time: .shortened))"
    }

    private var amountHelpText: String {
        if isSensitiveAmount && !revealsSensitiveAmount {
            return "Amount hidden"
        }
        return UsageAmountFormatter.exactAmountText(usage)
    }
}

private struct UsageAmountText: View {
    let usage: TokenUsage
    let isSensitiveAmount: Bool
    let revealsSensitiveAmount: Bool

    var body: some View {
        Group {
            if isSensitiveAmount {
                ZStack(alignment: .trailing) {
                    amountLabel(redactedAmountText)
                        .hidden()
                    amountLabel(revealedAmountText)
                        .hidden()
                    amountLabel(visibleAmountText)
                }
                .fixedSize(horizontal: true, vertical: false)
            } else {
                amountLabel(visibleAmountText)
            }
        }
        .help(helpText)
    }

    private var visibleAmountText: String {
        UsageAmountFormatter.amountText(
            usage,
            isSensitiveAmount: isSensitiveAmount,
            revealsSensitiveAmount: revealsSensitiveAmount
        )
    }

    private var redactedAmountText: String {
        UsageAmountFormatter.amountText(
            usage,
            isSensitiveAmount: true,
            revealsSensitiveAmount: false
        )
    }

    private var revealedAmountText: String {
        UsageAmountFormatter.amountText(
            usage,
            isSensitiveAmount: false,
            revealsSensitiveAmount: true
        )
    }

    private var helpText: String {
        if isSensitiveAmount && !revealsSensitiveAmount {
            return "Amount hidden"
        }
        return UsageAmountFormatter.exactAmountText(usage)
    }

    private func amountLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
    }
}

private struct UsageLine: View {
    let usage: TokenUsage
    let isSensitiveAmount: Bool
    @Binding var revealsSensitiveAmount: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(usage.label ?? usage.window.title)
                    .font(.caption.weight(.medium))
                Spacer()
                HStack(spacing: 6) {
                    UsageAmountText(
                        usage: usage,
                        isSensitiveAmount: isSensitiveAmount,
                        revealsSensitiveAmount: revealsSensitiveAmount
                    )
                    .layoutPriority(1)

                    if isSensitiveAmount {
                        Button {
                            revealsSensitiveAmount.toggle()
                        } label: {
                            Image(systemName: revealsSensitiveAmount ? "eye.slash" : "eye")
                                .font(.caption)
                                .frame(width: 14, height: 14)
                        }
                        .buttonStyle(.borderless)
                        .help(revealsSensitiveAmount ? "Hide amount" : "Show amount")
                    }
                }
            }

            if let ratio = usage.ratio {
                ProgressView(value: ratio)
                    .tint(tint)
                    .help(resetText)
            }

            if usage.window == .tokenQuota {
                Text(exactAmountText)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }

            if usage.resetDate != nil {
                TimelineView(.periodic(from: Date(), by: 30)) { timeline in
                    Label(resetText(now: timeline.date), systemImage: "clock")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .labelStyle(.titleAndIcon)
                }
            }
        }
    }

    private var exactAmountText: String {
        if isSensitiveAmount && !revealsSensitiveAmount {
            return "Amount hidden"
        }
        return UsageAmountFormatter.exactAmountText(usage)
    }

    private var tint: Color {
        UsageAmountFormatter.tint(for: usage)
    }

    private var resetText: String {
        guard let resetDate = usage.resetDate else {
            return "Reset time unavailable"
        }
        return "Resets \(resetDate.formatted(date: .abbreviated, time: .shortened))"
    }

    private func resetText(now: Date) -> String {
        guard let resetDate = usage.resetDate else {
            return "Reset time unavailable"
        }

        let remaining = Int(resetDate.timeIntervalSince(now).rounded(.up))
        if remaining <= 0 {
            return "Reset due · \(absoluteResetText(resetDate, now: now))"
        }
        return "Resets in \(durationText(seconds: remaining)) · \(absoluteResetText(resetDate, now: now))"
    }

    private func durationText(seconds: Int) -> String {
        if seconds < 60 {
            return "\(seconds)s"
        }

        let minutes = seconds / 60
        if minutes < 60 {
            return "\(minutes)m"
        }

        let hours = minutes / 60
        let remainingMinutes = minutes % 60
        if hours < 24 {
            return remainingMinutes == 0 ? "\(hours)h" : "\(hours)h \(remainingMinutes)m"
        }

        let days = hours / 24
        let remainingHours = hours % 24
        return remainingHours == 0 ? "\(days)d" : "\(days)d \(remainingHours)h"
    }

    private func absoluteResetText(_ date: Date, now: Date) -> String {
        if Calendar.current.isDate(date, inSameDayAs: now) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

