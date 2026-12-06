import Foundation
import Observation

// 残りの PFC からの相談（要件 N-09）。`openapi.yaml` の /v1/meal-consults と一対一で対応する。

/// 相談の状態。**知らない値は `unknown` に倒す**（`MealDraftStatus` と同じ）
enum MealConsultStatus: String, Codable, Sendable {
    case pending, running, answered, failed
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = MealConsultStatus(rawValue: raw) ?? .unknown
    }

    /// エージェントが返事を考えている最中か。**この間だけ取り直す**
    var isThinking: Bool { self == .pending || self == .running }
}

enum MealConsultRole: String, Codable, Sendable {
    case user, assistant
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = MealConsultRole(rawValue: raw) ?? .unknown
    }
}

/// 提案の品目の出所。
enum ConsultSource: String, Codable, Sendable {
    case chain, own, other
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ConsultSource(rawValue: raw) ?? .unknown
    }

    var label: String {
        switch self {
        case .chain: "店"
        case .own: "手持ち"
        case .other: "推定"
        case .unknown: "不明"
        }
    }
}

/// 相談での PFC。**kcal は小数のことがある**（`Macros` は整数で、そのままだと読めない）
struct ConsultMacros: Codable, Hashable, Sendable {
    let kcal: Double
    let proteinG: Double
    let fatG: Double
    let carbG: Double
}

struct ConsultSuggestionItem: Codable, Hashable, Sendable {
    let name: String
    let source: ConsultSource
    var qty: String?
    var kcal: Double?
    var proteinG: Double?
    var fatG: Double?
    var carbG: Double?
}

/// エージェントの提案。**記録されない。** 食べたら利用者が記録する
struct ConsultSuggestion: Codable, Hashable, Sendable {
    let title: String
    var place: String?
    let items: [ConsultSuggestionItem]
    let total: ConsultMacros
    var note: String?
}

struct MealConsultMessage: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let role: MealConsultRole
    let body: String
    /// 送った時点の残り。利用者のメッセージだけにある
    var remaining: ConsultMacros?
    var suggestions: [ConsultSuggestion]?
    let createdAt: String
}

struct MealConsult: Codable, Identifiable, Sendable {
    let id: UUID
    let date: String
    var status: MealConsultStatus
    let placeCandidates: [String]
    var error: String?
    let messages: [MealConsultMessage]
    let createdAt: String
    let updatedAt: String
}

/// 相談の画面の状態。
///
/// **返事は 1〜2 分かかる。** 送ったら閉じてよく、届いたら通知が来る。
/// 開いている間だけ数秒おきに取り直す（`MealAgentDraftReview` と同じ）。
@Observable
@MainActor
final class MealConsultModel {
    /// 表示している相談。nil なら次に送ったときに作る
    private(set) var consult: MealConsult?
    var message = ""
    /// 近くの店の候補（近い順）。**名前だけを送る**（N-06 と同じ）
    var places: [String] = []
    private(set) var isSending = false
    private(set) var errorMessage: String?
    /// その日の相談を読み終えたか。**読む前に送ると、既にある相談と別の相談ができる**
    private(set) var loaded = false
    private(set) var lookingUpPlaces = false
    /// `consult` を送信・切替で差し替えるたびに進める。
    /// **途中で差し替わった通信の結果は捨てる**（古い結果で新しい状態を上書きしない）
    private var generation = 0

    /// どの日の残りについての相談か
    let date: String
    private let api: APIClient
    private let location: LocationSource
    private let search: PlaceSearch
    private let sleep: @Sendable (Duration) async throws -> Void

    /// 本文の上限。openapi.yaml と揃える
    static let maxBody = 1000

    init(
        api: APIClient, date: String,
        location: LocationSource = NoLocation(), search: PlaceSearch = NoPlaceSearch(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.api = api
        self.date = date
        self.location = location
        self.search = search
        self.sleep = sleep
    }

    var canSend: Bool {
        let body = message.trimmingCharacters(in: .whitespacesAndNewlines)
        // 店名は最初の送信でしか送れない。探している間は待つ
        let ready = loaded && !(consult == nil && lookingUpPlaces)

        // **上限はサーバと同じくコードポイントで数える**（`count` は見た目の文字数）
        return ready && !body.isEmpty && body.unicodeScalars.count <= Self.maxBody && !isSending
    }

    /// その日の一番新しい相談を開く。**別の日の相談は出さない** —— 残りが違う
    func load() async {
        do {
            consult = try await api.listMealConsults().first { $0.date == date }
            loaded = true
            errorMessage = nil
        } catch {
            errorMessage = ((error as? LocalizedError)?.errorDescription ?? "相談を読み込めない") + "。閉じて開き直してください"
        }
    }

    /// 近くの店を引く。**許可が無ければ何もしない**（ここで権限は聞かない）
    func lookUpPlaces() async {
        guard location.permission == .granted else { return }
        lookingUpPlaces = true
        defer { lookingUpPlaces = false }
        guard let here = await location.current() else { return }
        places = placeCandidates(await search.places(near: here, radius: placeSearchRadius))
    }

    func send() async {
        guard canSend else { return }
        let typed = message
        let body = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let started = generation

        errorMessage = nil
        isSending = true
        defer { isSending = false }

        do {
            let sent = if let current = consult {
                try await api.addMealConsultMessage(id: current.id, body: body)
            } else {
                try await api.createMealConsult(date: date, body: body, places: places)
            }
            // 送っている間に切り替えたなら、送った相談はサーバにあるので開き直せば出る
            if generation == started { replace(with: sent) }
            // **送っている間に打ち直した文は消さない**
            if message == typed { message = "" }
        } catch {
            // **入力は消さない。** 打ち直しにさせない
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "送れない"
        }
    }

    /// 話を変える。次に送ったときに新しい相談になる
    func startNew() {
        replace(with: nil)
        errorMessage = nil
    }

    private func replace(with new: MealConsult?) {
        consult = new
        generation += 1
    }

    /// 返事を考えている間、数秒おきに取り直す。**返事か失敗が出たら止まる。**
    /// 取り直しに失敗しても止めない（止めると `status` が変わらず `.task` が再開しない）。
    /// 画面を閉じたら `.task` の cancel で `sleep` が投げて抜ける
    func pollWhileThinking(every interval: Duration = .seconds(3)) async {
        while let current = consult, current.status.isThinking {
            do {
                try await sleep(interval)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            let started = generation
            do {
                let fetched = try await api.mealConsult(id: current.id)
                guard generation == started else { continue }
                consult = fetched
                errorMessage = nil
            } catch {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? "読み込めない"
            }
        }
    }
}
