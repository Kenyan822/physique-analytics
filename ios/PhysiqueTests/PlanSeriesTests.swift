import Foundation
import Testing

@testable import PhysiqueCore

private func phase(_ name: String, _ from: String, _ to: String, _ kg: Double) -> PlanPhase {
    PlanPhase(name: name, startsOn: from, endsOn: to, goalKgPerWeek: kg)
}

private func weights(_ pairs: [(String, Double)]) -> [DailyMetrics] {
    pairs.map { DailyMetrics(id: UUID(), date: $0.0, weightKg: $0.1) }
}

@Suite("計画を体重グラフに重ねる（P-01 / #415）")
struct PlanSeriesTests {
    /// 2 週で -1.0kg、休み 1 週、1 週で -0.5kg
    private let phases = [
        phase("減量A", "2026-12-08", "2026-12-21", -0.5),
        phase("ブレイク", "2026-12-22", "2026-12-28", 0),
        phase("減量B", "2026-12-29", "2027-01-04", -0.5),
    ]

    @Test("起点は最初のフェーズが始まる前の実測（最大 7 回分の平均）")
    func anchorsOnRecentAverage() throws {
        let w = weights([("2026-12-01", 81), ("2026-12-03", 80), ("2026-12-05", 79)])
        let o = try #require(PlanSeries.overlay(phases, weights: w, today: "2026-12-05"))

        let first = try #require(o.line.first)
        #expect(first.label == "2026-12-08")
        #expect(first.value == 80)
    }

    @Test("フェーズごとに kg/週 で引き、休みは平ら")
    func followsPace() throws {
        let w = weights([("2026-12-05", 80)])
        let o = try #require(PlanSeries.overlay(phases, weights: w, today: "2026-12-05"))

        let byDay = Dictionary(uniqueKeysWithValues: o.line.map { ($0.label, $0.value) })
        // 終わりの翌日（= 次のフェーズの始まり）に点を打つ
        #expect(abs((byDay["2026-12-22"] ?? 0) - 79.0) < 1e-9)
        #expect(abs((byDay["2026-12-29"] ?? 0) - 79.0) < 1e-9)
        #expect(abs((byDay["2027-01-05"] ?? 0) - 78.5) < 1e-9)
    }

    @Test("帯は全フェーズ。今日を含むものに印")
    func bands() throws {
        let o = try #require(PlanSeries.overlay(phases, weights: [], today: "2026-12-23"))

        #expect(o.bands.map(\.name) == ["減量A", "ブレイク", "減量B"])
        #expect(o.bands.map(\.isCurrent) == [false, true, false])
    }

    @Test("実測が無ければ線は引かず、帯だけ出す")
    func noWeights() throws {
        let o = try #require(PlanSeries.overlay(phases, weights: [], today: "2026-12-05"))

        #expect(o.line.isEmpty)
        #expect(o.bands.count == 3)
    }

    @Test("**30 日より前に終わったフェーズは出さない**。昔の計画で横軸が伸びると今が潰れる")
    func dropsOldPhases() throws {
        let all = [phase("昔", "2026-09-01", "2026-10-31", -0.3)] + phases
        let o = try #require(PlanSeries.overlay(all, weights: [], today: "2026-12-05"))

        #expect(o.bands.first?.name == "減量A")
    }

    @Test("見る範囲は、出すフェーズの最初か 30 日前の早い方から、最後のフェーズの終わりまで")
    func range() throws {
        let o = try #require(PlanSeries.overlay(phases, weights: [], today: "2026-12-05"))

        #expect(o.from == "2026-11-05")
        #expect(o.to == "2027-01-04")
    }

    @Test("これからのフェーズが無ければ nil（計画が無いときは今までの表示）")
    func nothingAhead() {
        #expect(PlanSeries.overlay([phase("昔", "2026-09-01", "2026-10-31", -0.3)], weights: [], today: "2026-12-05") == nil)
        #expect(PlanSeries.overlay([], weights: [], today: "2026-12-05") == nil)
    }
}
