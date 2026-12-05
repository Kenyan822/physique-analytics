import Charts
import SwiftUI

/// 折れ線1つぶん。**体組成と食事で同じものを使う**（#307 / #308 / #318）。
///
/// 数字を並べるだけ。判定も提案もしない（ADR-0010）。
struct TrendChart: View {
    let points: [TrendPoint]
    let unit: String
    let span: TrendSpan
    let isLoading: Bool
    /// 記録が無いときに出す一文
    let emptyNote: String
    /// 重ねる計画（P-01 / #415）。あれば横軸を計画の終わりまで伸ばす
    var plan: PlanOverlay?

    /// タップした位置。**点と一致しない**ので、一番近い点に寄せる
    @State private var tappedAt: Date?

    private var selected: TrendPoint? {
        guard let tappedAt else { return nil }

        return TrendSeries.nearest(points, to: tappedAt)
    }

    var body: some View {
        if points.isEmpty, plan == nil {
            // **空のグラフを描かない。** 軸だけ出ても何も分からない
            ContentUnavailableView(
                isLoading ? "読み込み中" : "記録が無い",
                systemImage: "chart.xyaxis.line",
                description: Text(isLoading ? "" : emptyNote)
            )
            .frame(height: 340)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                readout
                chart
            }
        }
    }

    /// 選んだ点の数値。**選んでいなければ一番新しい点**を出す。
    /// 空にしておくと、タップするまで数字が1つも読めない。
    private var readout: some View {
        let p = selected ?? points.last

        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let p {
                Text(span.pointLabel(p.date))
                    .font(.subheadline).foregroundStyle(.secondary)
                Text(bodyText(p.value))
                    .font(.title2).bold().monospacedDigit()
                    .accessibilityIdentifier("trendValue")
                Text(unit).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if selected == nil {
                Text("最新").font(.caption2).foregroundStyle(.tertiary)
                    .accessibilityIdentifier("trendLatestHint")
            }
        }
        .frame(height: 30)
    }

    /// **計画が無いときは横軸を自動のままにする。** 今までの見え方を変えない
    @ViewBuilder
    private var chart: some View {
        if plan != nil {
            chartBody.chartXScale(domain: xDomain)
        } else {
            chartBody
        }
    }

    private var chartBody: some View {
        Chart {
            if let plan {
                planMarks(plan)
            }
            ForEach(points) { p in
            // series を分けないと、計画の点線と 1 本につながる
            LineMark(x: .value("日", p.date), y: .value(unit, p.value), series: .value("系列", "実測"))
                .interpolationMethod(.monotone)

            PointMark(x: .value("日", p.date), y: .value(unit, p.value))
                .symbolSize(selected?.id == p.id ? 120 : 16)

            if selected?.id == p.id {
                RuleMark(x: .value("日", p.date))
                    .foregroundStyle(.secondary.opacity(0.3))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
            }
        }
        // **0 を含めない。** 体重 70〜72kg を 0 から描くと真っ平らに見える
        .chartYScale(domain: .automatic(includesZero: false))
        .chartYAxisLabel(unit)
        .chartXAxis {
            // **自動整形に任せない。** 幅が足りないと月だけになり、
            // 2年ぶん並べると「どの6月か」が分からなくなる
            AxisMarks(values: .automatic(desiredCount: 5)) { value in
                AxisGridLine()
                AxisTick()
                AxisValueLabel {
                    if let d = value.as(Date.self) {
                        Text(span.axisLabel(d))
                    }
                }
            }
        }
        // **`chartXSelection` は使わない。** 単発のタップを拾わず、
        // 長押しドラッグでしか選べない。指1本で触って数値が出ないと使えない
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    // minimumDistance: 0 でタップもドラッグも同じ扱いになる
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { v in
                                guard let frame = proxy.plotFrame else { return }
                                let x = v.location.x - geo[frame].origin.x
                                if let date: Date = proxy.value(atX: x) {
                                    tappedAt = date
                                }
                            }
                    )
            }
        }
        .frame(height: 300)
        .accessibilityIdentifier("trendChart")
    }

    /// 計画の範囲（未来まで）
    private var xDomain: ClosedRange<Date> {
        guard let plan, let from = JST.date(from: plan.from), let to = JST.date(from: shiftDays(plan.to, 1)) else {
            return Date.now...Date.now
        }

        return from...to
    }

    /// フェーズの帯と、計画の体重（点線）。**実測より後ろに描く**
    @ChartContentBuilder
    private func planMarks(_ plan: PlanOverlay) -> some ChartContent {
        ForEach(Array(plan.bands.enumerated()), id: \.element.id) { i, b in
            if let from = JST.date(from: b.from), let to = JST.date(from: shiftDays(b.to, 1)) {
                RectangleMark(xStart: .value("始", from), xEnd: .value("終", to))
                    // 隣り合う帯を見分けられるよう、交互に濃さを変える
                    .foregroundStyle(Color.accentColor.opacity(b.isCurrent ? 0.18 : (i.isMultiple(of: 2) ? 0.06 : 0.11)))
            }
        }
        ForEach(plan.line) { p in
            LineMark(x: .value("日", p.date), y: .value(unit, p.value), series: .value("系列", "計画"))
                .foregroundStyle(.orange)
                .lineStyle(StrokeStyle(lineWidth: 2, dash: [5, 4]))
        }
    }
}
