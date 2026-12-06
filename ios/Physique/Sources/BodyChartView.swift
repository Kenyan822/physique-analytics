import SwiftUI

/// 体組成の推移（要件 A-06 / #307）。
///
/// **数値の推移を見るだけの画面。** 判定も提案もしない。
/// 事前に定義できない分析は MCP の担当（ADR-0010）。
struct BodyChartView: View {
    @State private var model: BodyChartModel

    init(api: APIClient, today: String = JST.dateString()) {
        _model = State(initialValue: BodyChartModel(api: api, today: today))
    }

    var body: some View {
        VStack(spacing: 12) {
            // 計画は体重で立てているので、計画を見ている間は体重に固定する
            if model.range != .plan {
                Picker("指標", selection: $model.metric) {
                    ForEach(BodyMetric.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("metricPicker")
            }

            Picker("粒度", selection: $model.range) {
                ForEach(BodyChartRange.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 240)
            .accessibilityIdentifier("spanPicker")

            TrendChart(
                points: model.points,
                unit: model.range == .plan ? BodyMetric.weight.unit : model.metric.unit,
                span: model.span,
                isLoading: model.isLoading,
                emptyNote: "\(model.span.days)日さかのぼって記録が見つからない",
                plan: model.plan
            )

            if let message = model.message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }

            if let plan = model.plan {
                PlanPhaseList(bands: plan.bands)
            }

            Spacer()
        }
        .padding()
        .navigationTitle("推移")
        .navigationBarTitleDisplayMode(.inline)
        // 粒度を変えると取る期間が変わるので読み直す。指標は同じデータで切り替わる
        .task(id: model.range) { await model.load() }
    }

}

/// 日・月・計画。**計画は未来まで横軸を伸ばす**（P-01 / #415）
enum BodyChartRange: String, CaseIterable, Identifiable {
    case daily = "日"
    case monthly = "月"
    case plan = "計画"

    var id: String { rawValue }
}

/// フェーズの一覧。帯だけでは名前とペースが読めない
private struct PlanPhaseList: View {
    let bands: [PlanBand]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(bands) { b in
                HStack(spacing: 8) {
                    Text(b.isCurrent ? "今" : "")
                        .font(.caption2.bold())
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 18)
                    Text(b.name).font(.subheadline)
                    Spacer()
                    Text(pace(b.kgPerWeek))
                        .font(.subheadline.monospacedDigit())
                    Text("\(short(b.from))〜\(short(b.to))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .fontWeight(b.isCurrent ? .semibold : .regular)
            }
        }
        .accessibilityIdentifier("planPhaseList")
    }

    private func pace(_ kg: Double) -> String {
        kg == 0 ? "維持" : String(format: "%+.2f kg/週", kg)
    }

    /// `2026-12-08` → `26/12/08`。年をまたぐので年も残す
    private func short(_ day: String) -> String {
        String(day.dropFirst(2)).replacingOccurrences(of: "-", with: "/")
    }
}

/// 推移グラフの状態。
@Observable
@MainActor
final class BodyChartModel {
    var metric: BodyMetric = .weight
    var range: BodyChartRange = .daily

    var span: TrendSpan { range == .monthly ? .monthly : .daily }

    private(set) var isLoading = false
    private(set) var message: String?
    /// 計画を見ているときだけ入る
    private(set) var plan: PlanOverlay?

    private var items: [DailyMetrics] = []
    private let api: APIClient
    private let today: String

    init(api: APIClient, today: String) {
        self.api = api
        self.today = today
    }

    var points: [TrendPoint] {
        let all = TrendSeries.points(items, range == .plan ? .weight : metric, span: span)
        guard let plan else { return all }

        return all.filter { $0.label >= plan.from }
    }

    func load() async {
        isLoading = true
        message = nil
        defer { isLoading = false }

        do {
            guard range == .plan else {
                plan = nil
                items = try await api.listDailyMetrics(from: shiftDays(today, -span.days), to: today)
                return
            }
            let phases = try await api.planPhases()
            guard let bare = PlanSeries.overlay(phases, weights: [], today: today) else {
                plan = nil
                items = try await api.listDailyMetrics(from: shiftDays(today, -span.days), to: today)
                message = "これからの計画が無い。フェーズは Web の計画で登録する"
                return
            }
            // 起点の平均を取るため、範囲より少し前から読む
            items = try await api.listDailyMetrics(from: shiftDays(bare.from, -30), to: today)
            plan = PlanSeries.overlay(phases, weights: items, today: today)
        } catch {
            // API が返した理由をそのまま見せる。何が悪いか分からないと直せない
            message = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
    }
}
