import PacerCore
import SwiftUI

struct IslandSideUsage: View {
    @ObservedObject var model: IslandModel

    private struct Metric: Identifiable {
        let label: String
        let value: String
        let tint: Color
        var help: String? = nil
        var id: String { label }
    }

    var body: some View {
        let quota = model.compactPresentation(showsStatus: false, allQuotaProviders: true).component(.quota).entries
        let entries = Dictionary(quota.map { ($0.provider, $0) }, uniquingKeysWith: { first, _ in first })
        VStack(alignment: .leading, spacing: 8) {
            IslandSectionHeader(title: L10n.text("layout.group.quota_balance")) { EmptyView() }
            if model.sidePlatforms.isEmpty {
                Text(L10n.text("side.no_platforms"))
                    .font(.system(size: 12)).foregroundStyle(PacerPalette.secondary)
                    .padding(.horizontal, IslandMetrics.rowInset)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: 2), spacing: 7) {
                    ForEach(model.sidePlatforms, id: \.self) { provider in
                        platformCard(provider, metrics: metrics(for: provider, entry: entries[provider]))
                    }
                }
                .padding(.horizontal, IslandMetrics.rowInset)
            }
        }
        .padding(.bottom, 5)
    }

    private func metrics(for provider: AgentProvider, entry: CompactBarPresentation.Entry?) -> [Metric] {
        if provider == .codex {
            return QuotaDashboardPresentation.Period.allCases.map { period in
                let reading = model.dashboardQuota(provider: provider, period: period)
                let value = reading.fraction.map { Int(($0 * 100).rounded()).formatted() + "%" } ?? "—"
                let tint = reading.availability == .stale ? PacerPalette.secondary : provider.tint
                return Metric(label: period.label, value: value, tint: tint, help: reading.classicHelp)
            }
        }
        let label: String
        switch HarnessRegistry.descriptor(for: provider)?.balance {
        case .wallet: label = L10n.text("layout.group.balance")
        case .accountCredits: label = L10n.text("side.available_credits")
        default: label = L10n.text("settings.remaining_quota")
        }
        let tint = entry?.dimmed == true ? PacerPalette.secondary : entry?.low == true ? PacerPalette.attention : provider.tint
        return [Metric(label: label, value: entry?.text ?? "—", tint: tint)]
    }

    private func platformCard(_ provider: AgentProvider, metrics: [Metric]) -> some View {
        let dense = model.sidePlatformCount == 4
        return VStack(alignment: .leading, spacing: dense ? 4 : 6) {
            HStack(spacing: 6) {
                ProviderAppIcon(provider: provider, size: 14)
                Text(provider.displayName)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(PacerPalette.secondary)
                    .lineLimit(1)
            }
            HStack(alignment: .top, spacing: 6) {
                ForEach(metrics) { metric in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(metric.value)
                            .font(.system(size: dense ? 14 : 17, weight: .semibold).monospacedDigit())
                            .foregroundStyle(metric.tint)
                            .lineLimit(1)
                            .minimumScaleFactor(0.65)
                        Text(metric.label)
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(PacerPalette.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(metric.help ?? metric.label)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: dense ? 62 : 70)
        .background(PacerPalette.overlay(0.085), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
    }
}
