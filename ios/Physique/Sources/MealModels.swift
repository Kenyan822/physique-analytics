import Foundation

/// 食事の区分。`openapi.yaml` の MealSlot と一対一で対応する。
enum MealSlot: String, Codable, CaseIterable, Sendable, Identifiable {
    case breakfast = "朝食"
    case lunch = "昼食"
    case dinner = "夕食"
    case snack = "間食"

    var id: String { rawValue }

    /// 時刻から推測する。
    ///
    /// **開くたびに選び直させない。** 外れていても1タップで直せる方が、
    /// 毎回4択から選ぶより速い。境界は食事の時間帯としてありがちな値で切った。
    static func suggested(at date: Date = Date(), calendar: Calendar = JST.calendar) -> MealSlot {
        switch calendar.component(.hour, from: date) {
        case 5..<11: return .breakfast
        case 11..<16: return .lunch
        case 16..<22: return .dinner
        default: return .snack
        }
    }
}

/// 手入力か AI 推定か。推定値の比率が高い週は分析の確度を下げて扱う
/// 記録の出どころ。
///
/// **知らない値で落ちないようにする。** サーバが先に増やしたとき、
/// 古いアプリが食事一覧を丸ごと読めなくなるのは割に合わない。
/// 区分が分からない方がまし（#252 で実際に踏みかけた）。
enum MealSource: String, Codable, Sendable {
    case manual
    case aiEstimated = "ai_estimated"
    /// kcal だけ入れて按分した記録（要件 N-01 / #252）
    case rough
    /// サーバだけが知っている値
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = MealSource(rawValue: raw) ?? .unknown
    }
}

struct Meal: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let date: String
    /// 食べた時刻 "HH:MM"（JST）。**過去の記録には無い**ので optional
    var at: String?
    var slot: MealSlot?
    /// **任意。** PFC だけの記録を許す（#188）
    var name: String?
    var qty: String?
    var kcal: Int?
    var proteinG: Double?
    var fatG: Double?
    var carbG: Double?
    var source: MealSource?
}

/// 記録するときに送る内容。
struct MealInput: Codable, Sendable {
    /// クライアントで振る。再送が冪等になる
    var id: UUID?
    var date: String
    /// 食べた時刻 "HH:MM"（JST）。**送ればサーバが区分を導出する**ので、
    /// 区分を選ばせる必要が無い
    var at: String?
    var slot: MealSlot?
    var name: String?
    var qty: String?
    var kcal: Int?
    var proteinG: Double?
    var fatG: Double?
    var carbG: Double?
    var source: MealSource?
}

/// 過去の記録から作る候補（要件 N-02）。
///
/// **食品マスタを持たない。** 記録がそのままマスタになる
struct MealSuggestion: Codable, Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let count: Int
    var lastDate: String?
    var qty: String?
    var kcal: Int?
    var proteinG: Double?
    var fatG: Double?
    var carbG: Double?
}

/// 手で決めた摂取目標（要件 N-05）。
///
/// **期間で1つ。** フェーズ単位で変えるもので、日ごとに持つのは過剰
struct ManualTargets: Codable, Sendable {
    var proteinG: Double
    var fatG: Double
    var carbG: Double
    /// PFC から計算した値。**送っても無視される**
    var kcal: Int?
}

struct Macros: Codable, Hashable, Sendable {
    let kcal: Int
    let proteinG: Double
    let fatG: Double
    let carbG: Double
}

/// その日の摂取目標（要件 N-05）。
struct DailyTargets: Codable, Sendable {
    let date: String
    var phase: String?
    var target: Macros?
    /// 目標がどこから来たか。`manual` は手で決めた値（#195）
    var targetSource: String?
    var consumed: Macros?
    var note: String?
}

/// その日の合計。
struct MealTotals: Sendable, Equatable {
    var kcal: Int
    var proteinG: Double
    var fatG: Double
    var carbG: Double
    /// PFC が入っていない記録の数。**0 として足さない** ——
    /// 0 と混ぜると「食べたが記録が雑」と「食べていない」が同じに見える
    var withoutMacros: Int

    init(kcal: Int, proteinG: Double, fatG: Double, carbG: Double, withoutMacros: Int) {
        self.kcal = kcal
        self.proteinG = proteinG
        self.fatG = fatG
        self.carbG = carbG
        self.withoutMacros = withoutMacros
    }

    init(of meals: [Meal]) {
        kcal = meals.compactMap(\.kcal).reduce(0, +)
        proteinG = meals.compactMap(\.proteinG).reduce(0, +)
        fatG = meals.compactMap(\.fatG).reduce(0, +)
        carbG = meals.compactMap(\.carbG).reduce(0, +)
        withoutMacros = meals.filter {
            $0.kcal == nil && $0.proteinG == nil && $0.fatG == nil && $0.carbG == nil
        }.count
    }

    /// 目標に対する残り。**超えたら負のまま返す** ——
    /// 0 で止めると「あとどれだけ削るか」が分からない
    func remaining(from target: Macros) -> Macros {
        Macros(
            kcal: target.kcal - kcal,
            proteinG: target.proteinG - proteinG,
            fatG: target.fatG - fatG,
            carbG: target.carbG - carbG
        )
    }
}

/// 下書きから記録したあとに、どの日を開いて何と出すか（N-06）。
///
/// **記録されるのは写真の撮影日で、今開いている日とは限らない。** 確認待ちから
/// 消えるだけだと「消えた」「登録されていない」と受け取られた。
struct DraftRecordedNotice: Equatable, Sendable {
    let date: String
    let message: String

    /// 1つの下書きの品目は同じ日に入るので、日付は先頭のものを見る。
    /// **区分は揃っているときだけ出す。** 混ざっていたらどれか1つを言うと嘘になる
    init?(meals: [Meal]) {
        guard let first = meals.first else { return nil }

        date = first.date
        let day = JST.monthDayString(from: date)
        let slots = Set(meals.filter { $0.date == first.date }.map(\.slot))
        if slots.count == 1, let slot = slots.first ?? nil {
            message = "\(day) の\(slot.rawValue)に記録しました"
        } else {
            message = "\(day) に記録しました"
        }
    }
}
