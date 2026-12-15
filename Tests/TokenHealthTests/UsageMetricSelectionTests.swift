import Foundation
import Testing
@testable import TokenHealth

struct UsageMetricSelectionTests {
    @Test
    func ranksQuotaWindowsInDisplayOrder() {
        let fiveHours = TokenUsage(window: .fiveHours, used: 1, limit: 10)
        let week = TokenUsage(window: .week, used: 1, limit: 10)
        let month = TokenUsage(window: .month, used: 1, limit: 10)
        let mcp = TokenUsage(window: .mcpMonth, used: 1, limit: 10)
        let video = TokenUsage(window: .videoGift, used: 1, limit: 10)

        #expect(UsageMetricSelection.rank(fiveHours) < UsageMetricSelection.rank(week))
        #expect(UsageMetricSelection.rank(week) < UsageMetricSelection.rank(month))
        #expect(UsageMetricSelection.rank(month) < UsageMetricSelection.rank(mcp))
        #expect(UsageMetricSelection.rank(mcp) < UsageMetricSelection.rank(video))
    }

    @Test
    func treatsLabelledModelBucketsAsNotAccountLevel() {
        let account = TokenUsage(window: .fiveHours, used: 1, limit: 10)
        let bucket = TokenUsage(window: .fiveHours, label: "gpt-5 · 5h", used: 1, limit: 10)
        let cursorPool = TokenUsage(window: .month, label: "Auto + Composer", used: 1, limit: 10)

        #expect(UsageMetricSelection.isAccountLevel(account))
        #expect(!UsageMetricSelection.isAccountLevel(bucket))
        #expect(UsageMetricSelection.isAccountLevel(cursorPool))
    }

    @Test
    func classifiesQuotaWindows() {
        #expect(UsageMetricSelection.isQuotaWindow(TokenUsage(window: .fiveHours, used: 1, limit: 10)))
        #expect(UsageMetricSelection.isQuotaWindow(TokenUsage(window: .week, used: 1, limit: 10)))
        #expect(UsageMetricSelection.isQuotaWindow(TokenUsage(window: .month, used: 1, limit: 10)))
        #expect(UsageMetricSelection.isQuotaWindow(TokenUsage(window: .mcpMonth, used: 1, limit: 10)))
        #expect(UsageMetricSelection.isQuotaWindow(TokenUsage(window: .videoGift, used: 1, limit: 10)))
        // GenericHTTP 的总额度：卡片对它也画进度条，钉住项不能漏。
        #expect(UsageMetricSelection.isQuotaWindow(TokenUsage(window: .tokenQuota, used: 1, limit: 10)))

        #expect(!UsageMetricSelection.isQuotaWindow(TokenUsage(window: .balance, used: 0, limit: nil)))
        #expect(!UsageMetricSelection.isQuotaWindow(TokenUsage(window: .todayCost, used: 0, limit: nil)))
        #expect(!UsageMetricSelection.isQuotaWindow(TokenUsage(window: .todayTokens, used: 0, limit: nil)))
        #expect(!UsageMetricSelection.isQuotaWindow(TokenUsage(window: .todayRequests, used: 0, limit: nil)))
        #expect(!UsageMetricSelection.isQuotaWindow(TokenUsage(window: .sevenDaysTokens, label: "7d Token total", used: 5, limit: nil)))
        #expect(!UsageMetricSelection.isQuotaWindow(TokenUsage(window: .sevenDaysTools, used: 5, limit: nil)))
    }

    @Test
    func pinnedMetricsIncludeTheTotalTokenQuota() {
        // 同一个窗口不能在卡片上有比例、在菜单栏上却是空槽。
        // tokenQuota 的 rank 是 4，排在 5h 的 10 之前，沿用卡片既有顺序。
        let usages = [
            TokenUsage(window: .fiveHours, used: 10, limit: 100),
            TokenUsage(window: .tokenQuota, used: 40, limit: 100)
        ]
        let pinned = UsageMetricSelection.pinnedMetrics(from: usages, kind: .genericHTTP)

        #expect(pinned.map(\.window) == [.tokenQuota, .fiveHours])
    }

    @Test
    func pinnedMetricsTakeEveryQuotaWindow() {
        let usages = [
            TokenUsage(window: .week, used: 10, limit: 100),
            TokenUsage(window: .fiveHours, used: 10, limit: 100),
            TokenUsage(window: .mcpMonth, used: 10, limit: 100),
            TokenUsage(window: .todayTokens, label: "Today tokens total", used: 10, limit: nil)
        ]
        let pinned = UsageMetricSelection.pinnedMetrics(from: usages, kind: .zhipuCode)

        #expect(pinned.map(\.window) == [.fiveHours, .week, .mcpMonth])
    }

    @Test
    func pinnedMetricsDropCodexModelBuckets() {
        let usages = [
            TokenUsage(window: .fiveHours, used: 10, limit: 100),
            TokenUsage(window: .fiveHours, label: "gpt-5 · 5h", used: 10, limit: 100),
            TokenUsage(window: .week, used: 10, limit: 100)
        ]
        let pinned = UsageMetricSelection.pinnedMetrics(from: usages, kind: .codex)

        #expect(pinned.count == 2)
        #expect(pinned.allSatisfy { UsageMetricSelection.isAccountLevel($0) })
    }

    @Test
    func pinnedMetricsOrderCursorPoolsByTheirLabel() {
        let usages = [
            TokenUsage(window: .month, label: "Grokbot", used: 10, limit: 100),
            TokenUsage(window: .month, label: "API", used: 10, limit: 100),
            TokenUsage(window: .month, label: "Auto + Composer", used: 10, limit: 100)
        ]
        let pinned = UsageMetricSelection.pinnedMetrics(from: usages, kind: .cursor)

        #expect(pinned.map(\.label) == ["Auto + Composer", "API", "Grokbot"])
    }

    /// Grok Bot 是 `.week` 池，另外两条是 `.month`。按 window 排序会把它顶到最前面，
    /// 菜单栏上第一根条会莫名其妙换人 —— 所以 Cursor 的池顺序按 label 定，压过 window。
    @Test
    func pinnedMetricsKeepCursorPoolOrderAcrossWindowKinds() {
        let usages = [
            TokenUsage(window: .week, label: "Grok Bot", used: 13, limit: 100, unit: "%"),
            TokenUsage(window: .month, label: "API", used: 74, limit: 100, unit: "%"),
            TokenUsage(window: .month, label: "Auto + Composer", used: 10, limit: 100, unit: "%")
        ]
        let pinned = UsageMetricSelection.pinnedMetrics(from: usages, kind: .cursor)

        #expect(pinned.map(\.label) == ["Auto + Composer", "API", "Grok Bot"])
    }

    @Test
    func pinnedMetricsAreEmptyWhenNothingHasAQuota() {
        let usages = [
            TokenUsage(window: .balance, label: "Balance CNY", used: 0, limit: nil, unit: "CNY", displayValue: "12.34 CNY")
        ]
        #expect(UsageMetricSelection.pinnedMetrics(from: usages, kind: .deepSeek).isEmpty)
    }

    @Test
    func pinnedMetricsSkipQuotaWindowsWithoutALimit() {
        // GenericHTTP 一类的接口可能只给 used 不给 limit。卡片在这种情况下不画进度条，
        // 钉住项也必须一致，否则空槽会被读成「用了 0%」。
        let usages = [
            TokenUsage(window: .fiveHours, used: 10, limit: 100),
            TokenUsage(window: .week, used: 10, limit: nil),
            TokenUsage(window: .month, used: 10, limit: 0)
        ]
        let pinned = UsageMetricSelection.pinnedMetrics(from: usages, kind: .genericHTTP)

        #expect(pinned.map(\.window) == [.fiveHours])
    }

    @Test
    func sortingIsStableForEqualRanks() {
        let usages = [
            TokenUsage(window: .week, used: 1, limit: 10),
            TokenUsage(window: .fiveHours, used: 1, limit: 10)
        ]
        #expect(UsageMetricSelection.sorted(usages, kind: .kimiCode).map(\.window) == [.fiveHours, .week])
    }

    @Test
    func googleAIKeepsEachModelGroupsWindowsTogether() {
        // 通用排序只看 window，会把这四个交错成 [Claude 5h, Gemini 5h, Claude Week, Gemini Week] ——
        // 同一组的两条被拆到两头，读起来像两件不相干的事。Google AI 要的是「一个模型组的两条挨着」。
        let usages = googleAIUsages()

        #expect(
            UsageMetricSelection.sorted(usages, kind: .googleAI).map(\.label) == [
                "Gemini 5h", "Gemini Week", "Claude & GPT 5h", "Claude & GPT Week"
            ]
        )
    }

    @Test
    func googleAIPinsAllFourWindows() {
        // 两个模型组各两条，四条都是额度窗口，钉住项一根都不能少。
        let pinned = UsageMetricSelection.pinnedMetrics(from: googleAIUsages(), kind: .googleAI)

        #expect(pinned.count == 4)
        #expect(pinned.allSatisfy { $0.ratio != nil })
    }

    private func googleAIUsages() -> [TokenUsage] {
        [
            TokenUsage(window: .week, label: "Gemini Week", used: 60, limit: 100, unit: "%"),
            TokenUsage(window: .fiveHours, label: "Gemini 5h", used: 0, limit: 100, unit: "%"),
            TokenUsage(window: .week, label: "Claude & GPT Week", used: 0, limit: 100, unit: "%"),
            TokenUsage(window: .fiveHours, label: "Claude & GPT 5h", used: 0, limit: 100, unit: "%")
        ]
    }

    /// Antigravity 给一部分账号另外开的一个池，只在有它的账号上出现。
    private func argonUsage() -> TokenUsage {
        TokenUsage(window: .week, label: "Gemini 4 Argon Week", used: 61, limit: 100, unit: "%")
    }

    @Test
    func googleAIMenuBarIncludesBothFiveHourAndWeeklyWindows() {
        // 菜单栏同时展示 5h 和 Week，按模型组排在一起，只看 5h 不够反映周额度消耗。
        let metrics = UsageMetricSelection.menuBarMetrics(from: googleAIUsages(), kind: .googleAI)

        #expect(metrics.map(\.label) == ["Gemini 5h", "Gemini Week", "Claude & GPT 5h", "Claude & GPT Week"])
    }

    @Test
    func googleAIMenuBarKeepsTheArgonPoolAlongsideFiveHourAndWeeklyWindows() {
        let usages = googleAIUsages() + [argonUsage()]

        let metrics = UsageMetricSelection.menuBarMetrics(from: usages, kind: .googleAI)

        #expect(
            metrics.map(\.label) == [
                "Gemini 5h", "Gemini Week", "Claude & GPT 5h", "Claude & GPT Week", "Gemini 4 Argon Week"
            ]
        )
    }

    @Test
    func googleAIMenuBarShowsWeeklyEvenWhenOnlyOneGroupIsReturned() {
        // Cloud Code 仅返回 Claude & GPT 一组时，菜单栏也必须带上周额度，而不是只剩一条 5h。
        let usages = [
            TokenUsage(window: .week, label: "Claude & GPT Week", used: 28, limit: 100, unit: "%"),
            TokenUsage(window: .fiveHours, label: "Claude & GPT 5h", used: 0, limit: 100, unit: "%")
        ]

        let metrics = UsageMetricSelection.menuBarMetrics(from: usages, kind: .googleAI)

        #expect(metrics.map(\.label) == ["Claude & GPT 5h", "Claude & GPT Week"])
    }

    @Test
    func everyOtherProviderKeepsEveryPinnedWindow() {
        // 别的 Provider 没有这个上限 —— 这条规则是 Google AI 的额度形状逼出来的，不是通用偏好。
        let usages = [
            TokenUsage(window: .fiveHours, used: 1, limit: 10),
            TokenUsage(window: .week, used: 1, limit: 10),
            TokenUsage(window: .month, used: 1, limit: 10),
            TokenUsage(window: .mcpMonth, used: 1, limit: 10)
        ]

        #expect(UsageMetricSelection.menuBarMetrics(from: usages, kind: .zhipuCode).count == 4)
    }

    @Test
    func anUnknownGoogleGroupIsRankedAfterTheTwoKnownOnes() {
        // 名字里带 Gemini 不代表它属于 Gemini 那个池，只有名字完全对上才算。
        #expect(UsageMetricSelection.googleAIGroupRank("Gemini 5h") == 0)
        #expect(UsageMetricSelection.googleAIGroupRank("Claude & GPT 5h") == 1)
        #expect(UsageMetricSelection.googleAIGroupRank("Gemini 4 Argon Week") == 2)
    }

    @Test
    func theArgonPoolSortsAfterTheTwoKnownGroups() {
        let usages = googleAIUsages() + [argonUsage()]

        #expect(
            UsageMetricSelection.sorted(usages, kind: .googleAI).map(\.label) == [
                "Gemini 5h", "Gemini Week", "Claude & GPT 5h", "Claude & GPT Week", "Gemini 4 Argon Week"
            ]
        )
    }

    @Test
    func theDetailHeadlineStillCarriesEveryWindow() {
        // 菜单栏砍掉的周额度必须还在浮层里，否则那些数字就彻底没地方看了。
        let usages = googleAIUsages() + [argonUsage()]

        #expect(UsageMetricSelection.pinnedMetrics(from: usages, kind: .googleAI).count == 5)
    }
}
