import Foundation

/// 減量のフェーズ（`GET /v1/plan` の `phases`）。
struct PlanPhase: Codable, Hashable, Sendable {
    let name: String
    let startsOn: String
    let endsOn: String
    /// 週あたりの体重変化の目標。負なら減量
    let goalKgPerWeek: Double
}

/// `GET /v1/plan` のうち、グラフに使う分だけ
struct PlanPhases: Decodable, Sendable {
    let phases: [PlanPhase]
}

/// フェーズの帯。
struct PlanBand: Identifiable, Hashable, Sendable {
    let name: String
    let from: String
    let to: String
    let kgPerWeek: Double
    /// 今日を含むか
    let isCurrent: Bool

    var id: String { from }
}

/// 体重グラフに重ねる計画。
struct PlanOverlay: Sendable, Equatable {
    /// 横軸の範囲（`yyyy-MM-dd`）。未来まで伸びる
    let from: String
    let to: String
    let bands: [PlanBand]
    /// 計画の体重。フェーズの始まりと終わりの翌日に点を打つ。実測が無ければ空
    let line: [TrendPoint]
}

/// 計画の体重ラインを引く（P-01 / #415）。
///
/// **起点は実測。** 計画を立てたときの体重から引くと、そこから外れた分が
/// ずっと残って「今からどう落とすか」が読めない。最初のフェーズが始まる前の
/// 直近の実測（最大 7 回分の平均）から引く。
enum PlanSeries {
    /// これより前に終わったフェーズは出さない。昔の計画で横軸が伸びると今が潰れる
    static let lookbackDays = 30

    static func overlay(_ phases: [PlanPhase], weights: [DailyMetrics], today: String) -> PlanOverlay? {
        let cutoff = shiftDays(today, -lookbackDays)
        let shown = phases
            .filter { $0.endsOn >= cutoff }
            .sorted { $0.startsOn < $1.startsOn }
        guard let first = shown.first, let last = shown.max(by: { $0.endsOn < $1.endsOn }) else {
            return nil
        }

        let bands = shown.map {
            PlanBand(name: $0.name, from: $0.startsOn, to: $0.endsOn, kgPerWeek: $0.goalKgPerWeek,
                     isCurrent: $0.startsOn <= today && today <= $0.endsOn)
        }

        return PlanOverlay(
            from: min(first.startsOn, cutoff), to: last.endsOn, bands: bands,
            line: line(shown, anchor: anchor(weights, before: first.startsOn))
        )
    }

    /// 始まる日までの実測のうち、新しい 7 回分の平均
    private static func anchor(_ weights: [DailyMetrics], before day: String) -> Double? {
        let recent = weights
            .filter { $0.date <= day && $0.weightKg != nil }
            .sorted { $0.date > $1.date }
            .prefix(7)
            .compactMap(\.weightKg)
        guard !recent.isEmpty else { return nil }

        return recent.reduce(0, +) / Double(recent.count)
    }

    private static func line(_ phases: [PlanPhase], anchor: Double?) -> [TrendPoint] {
        guard var w = anchor else { return [] }

        var out: [TrendPoint] = []
        for p in phases {
            guard let start = JST.date(from: p.startsOn) else { continue }
            let next = shiftDays(p.endsOn, 1)
            guard let end = JST.date(from: next) else { continue }

            if out.last?.label != p.startsOn {
                out.append(TrendPoint(label: p.startsOn, date: start, value: w))
            }
            // 端末の暦に頼らない。JST の 0 時どうしなので日数は割り切れる
            let days = (end.timeIntervalSince(start) / 86_400).rounded()
            w += p.goalKgPerWeek * days / 7
            out.append(TrendPoint(label: next, date: end, value: w))
        }

        return out
    }
}
