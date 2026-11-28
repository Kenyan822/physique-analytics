import Foundation
import Observation

// 食事の写真をエージェントに渡し、提案を確認して記録する（要件 N-06 / ADR-0019）。
//
//     撮る（写真 N 枚 + 一言）→ 下書き pending → 約1分 → proposed → 確認して記録
//                                         ↑                  │
//                                         └──── 文章で修正 ───┘

// MARK: - 撮って送る

/// 写真を撮って送る画面のモデル。
///
/// **送ったら閉じてよい。** 推定は約1分かかるので、ここでは待たない。
@Observable
@MainActor
final class MealDraftComposer {
    /// 1件に付けられる写真（`openapi.yaml` の maxItems）
    static let maxPhotos = 8

    /// 撮った・選んだままの写真。**EXIF を読むために元のまま持つ**
    /// （JPEG に直すと EXIF が落ちる）。送る直前に直す
    private(set) var photos: [Data] = []
    /// 一言。音声はキーボードのマイクで入れられるので、自前の録音は持たない
    var note = ""
    /// 送る店の候補（近い順・名前だけ）
    private(set) var places: [String] = []
    /// 候補を写真の撮った場所から引いたか（画面の書き分けに使う）
    private(set) var placesFromPhoto = false
    private(set) var lookingUpPlaces = false
    private(set) var isSending = false
    private(set) var errorMessage: String?

    private let api: APIClient
    /// **緯度経度はここから出ない。** 店を引くのに使うだけで、送るのは店名
    private let location: LocationSource
    private let search: PlaceSearch

    init(api: APIClient, location: LocationSource, search: PlaceSearch) {
        self.api = api
        self.location = location
        self.search = search
    }

    var remainingPhotos: Int { max(0, Self.maxPhotos - photos.count) }
    /// **写真か一言のどちらかがあれば送れる**（#402）。撮り忘れても、文章だけで頼める。
    /// 空白だけの一言はサーバが 422 で弾くので、押せないようにする
    var canSubmit: Bool {
        let hasNote = !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return (!photos.isEmpty || hasNote) && !isSending
    }

    /// 店の候補を誘うか。**聞いていないときだけ。** 断られていれば出さない。
    /// 写真に撮った場所が入っていれば、今いる場所は要らないので誘わない
    var canOfferPlaces: Bool {
        location.permission == .notDetermined && places.isEmpty && mealLocation(photos) == nil
    }

    func add(_ photo: Data) {
        guard remainingPhotos > 0 else { return }
        photos.append(photo)
        // **撮った場所が入った写真なら、その場で引く。** 許可は要らない（地図の検索だけ）
        if photoLocation(photo) != nil {
            Task { await lookUpPlaces() }
        }
    }

    func removePhoto(at index: Int) {
        guard photos.indices.contains(index) else { return }
        photos.remove(at: index)
    }

    /// 周辺の店を引く。**許可が無ければ何もしない**（候補なしで送る）。
    ///
    /// ここで権限を聞かないのは、撮った直後にダイアログで止めないため。
    /// 聞くのは `enablePlaces` を押したときだけ（MealModel の近い順と同じ方針）
    ///
    /// **写真に撮った場所があれば、そこで引く。** 後からライブラリの写真を送るとき、
    /// 今いる場所は食べた店と関係ない。撮った場所なら許可も要らない
    func lookUpPlaces() async {
        if let spot = mealLocation(photos) {
            lookingUpPlaces = true
            defer { lookingUpPlaces = false }

            places = placeCandidates(await search.places(near: spot, radius: placeSearchRadius))
            placesFromPhoto = true

            return
        }

        guard location.permission == .granted else { return }

        lookingUpPlaces = true
        defer { lookingUpPlaces = false }

        guard let here = await location.current() else { return }
        places = placeCandidates(await search.places(near: here, radius: placeSearchRadius))
        placesFromPhoto = false
    }

    /// 画面を開いたときに裏で引き始める。**送るまでに終わっていればよい**
    func startLookingUpPlaces() {
        guard location.permission == .granted, !lookingUpPlaces else { return }
        lookingUpPlaces = true
        Task { await lookUpPlaces() }
    }

    /// 店の候補を使う。**ここで初めて権限を聞く**
    func enablePlaces() async {
        if location.permission == .notDetermined {
            _ = await location.request()
        }
        await lookUpPlaces()
    }

    /// 送る。成功したら作られた下書きを返す。
    ///
    /// **失敗したら閉じない。** 写真と一言を持ったまま、理由を出す。
    func submit() async -> MealAgentDraft? {
        guard canSubmit else { return nil }
        errorMessage = nil

        // **全部 JPEG に直す。** HEIC はサーバが弾く（ADR-0019）
        var jpegs: [Data] = []
        for (i, photo) in photos.enumerated() {
            guard let jpeg = jpegForDraft(photo) else {
                errorMessage = "\(i + 1)枚目の写真を読めない。外して送り直す"

                return nil
            }
            jpegs.append(jpeg)
        }

        isSending = true
        defer { isSending = false }

        // 店を引いている途中なら少しだけ待つ。**待ちすぎない** —— 候補が無くても
        // エージェントは写真とレシートから店を探せる
        await waitForPlaces(upTo: .seconds(3))

        do {
            return try await api.createMealDraft(MealDraftUpload(
                photos: jpegs,
                takenAt: mealTakenAt(photos),
                places: places,
                note: note
            ))
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "送れない"

            return nil
        }
    }

    /// 店を引き終わるまで待つ。**上限を超えたら待たずに進む。**
    ///
    /// `Task.value` を待つと、終わるまで抜けられない（タスクグループで競わせても、
    /// グループは子が全部終わるまで戻らない）。旗を見て抜ける方が単純
    private func waitForPlaces(upTo limit: Duration) async {
        let deadline = ContinuousClock.now + limit
        while lookingUpPlaces, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

// MARK: - 確認待ちの一覧

/// 確認待ちの下書き。
///
/// **プッシュ通知が使えない**（無料の Personal Team で署名している。ADR-0019）。
/// アプリを開いたとき・画面に戻ったときに取り直す。
@Observable
@MainActor
final class MealDraftsModel {
    private(set) var drafts: [MealAgentDraft] = []
    private(set) var errorMessage: String?

    private let api: APIClient

    init(api: APIClient) {
        self.api = api
    }

    /// 見に行く必要がある件数。**バッジに出す。**
    ///
    /// 推定中のものは数えない。開いても「推定中」しか出ず、行く意味が無い
    var readyCount: Int {
        drafts.filter { $0.status == .proposed || $0.status == .failed }.count
    }

    var estimatingCount: Int { drafts.filter { $0.status.isEstimating }.count }

    func refresh() async {
        do {
            drafts = try await api.listMealDrafts()
            errorMessage = nil
        } catch {
            // **一覧が出ないだけ。** 食事の記録そのものは続けられる
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "確認待ちを読み込めない"
        }
    }

    /// 送った下書きを先頭に足す。**取り直さない** —— 送った直後に一覧を開いても出るように
    func didSend(_ draft: MealAgentDraft) {
        drafts.removeAll { $0.id == draft.id }
        drafts.insert(draft, at: 0)
    }

    /// 開いた先で状態が変わった。一覧の表示も合わせる
    func didUpdate(_ draft: MealAgentDraft) {
        guard let i = drafts.firstIndex(where: { $0.id == draft.id }) else { return }
        drafts[i] = draft
    }

    /// 記録した・破棄した。**確認待ちではなくなる**
    func didClose(_ id: UUID) {
        drafts.removeAll { $0.id == id }
    }
}

// MARK: - 提案を確認する

/// 提案の1品の入力欄。**数値は文字列のまま持つ**（MealDraft と同じ理由。
/// 「38.」と打った時点で丸められると続きが打てない）。
struct MealDraftItemForm: Identifiable, Equatable, Sendable {
    let id = UUID()
    var name = ""
    var qty = ""
    var kcal = ""
    var proteinG = ""
    var fatG = ""
    var carbG = ""
    /// 反映したオプション。**直せない**（記録には残らない。表示だけ）
    var options: [String] = []

    init(_ item: MealDraftItem) {
        name = item.name
        qty = item.qty ?? ""
        kcal = item.kcal.map(String.init) ?? ""
        // **値が無ければ空欄。** 0 と「分からない」を混ぜない
        proteinG = item.proteinG.map(numberText) ?? ""
        fatG = item.fatG.map(numberText) ?? ""
        carbG = item.carbG.map(numberText) ?? ""
        options = item.options
    }

    /// 送る形にする。**読めない数字があれば nil。** 黙って 0 や空にしない
    func toItem() -> MealDraftItem? {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return nil }

        var item = MealDraftItem(name: n, options: options)
        let q = qty.trimmingCharacters(in: .whitespaces)
        item.qty = q.isEmpty ? nil : q

        guard let k = optional(kcal, Int.init),
              let p = optional(proteinG, Double.init),
              let f = optional(fatG, Double.init),
              let c = optional(carbG, Double.init)
        else { return nil }
        item.kcal = k
        item.proteinG = p
        item.fatG = f
        item.carbG = c

        return item
    }

    /// 空欄は「値なし」（`.some(nil)`）、読めなければ nil
    private func optional<T>(_ s: String, _ parse: (String) -> T?) -> T?? {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return .some(nil) }
        guard let v = parse(t) else { return nil }

        return .some(v)
    }
}

/// 提案を確認する画面のモデル。
@Observable
@MainActor
final class MealDraftDetailModel {
    private(set) var draft: MealAgentDraft
    /// 提案の品目。**確定前に手で直せる**
    var items: [MealDraftItemForm]
    /// 文章での修正。撮影時の一言と同じ扱い（ADR-0019）
    var message = ""
    private(set) var errorMessage: String?
    private(set) var isWorking = false
    /// 記録した・破棄した。画面を閉じる合図
    private(set) var isClosed = false
    /// 記録した食事。**呼ぶ側が一覧を取り直すのに使う**
    private(set) var confirmed: [Meal] = []
    /// 質問への答え（質問の番号 → 選んだもの）。**送るまでは手元に溜める**
    private var answers: [Int: String] = [:]

    private let api: APIClient
    /// 取り直しの間隔を待つ。**テストで差し替える**（数秒待たせない・止められたことを再現する）
    private let sleep: @Sendable (Duration) async throws -> Void

    init(
        api: APIClient, draft: MealAgentDraft,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.api = api
        self.draft = draft
        self.sleep = sleep
        items = (draft.proposal?.items ?? []).map(MealDraftItemForm.init)
    }

    var isEstimating: Bool { draft.status.isEstimating }

    /// 記録できるか。**推定し直している最中は押させない**（サーバも 409 で弾く）
    var canConfirm: Bool { draft.status == .proposed && !items.isEmpty && !isWorking }

    var canSendMessage: Bool {
        !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isWorking
    }

    /// エージェントからの質問。無ければ空
    var questions: [MealProposalQuestion] { draft.proposal?.questions ?? [] }

    /// 答えを送れるか。1つでも選んでいれば送れる
    var canAnswer: Bool { !answers.isEmpty && !isWorking }

    func chosen(for question: Int) -> String? { answers[question] }

    /// 答えを選ぶ。**同じものをもう一度押すと外す**（選び間違いを戻せる）
    func choose(_ choice: String, for question: Int) {
        guard questions.indices.contains(question) else { return }
        answers[question] = answers[question] == choice ? nil : choice
    }

    /// 選んだ答えを、一言と一緒に1回で送る。
    ///
    /// **質問ごとに送らない。** 送るたびに最初から推定し直すので、3つ答えると3回走る。
    /// 答えは「質問 → 答え」の文章にする。エージェントには一言・修正と同じものとして届く
    func sendAnswers() async {
        guard canAnswer else { return }

        var lines = answers.keys.sorted().compactMap { i -> String? in
            guard questions.indices.contains(i), let a = answers[i] else { return nil }

            return "\(questions[i].text) → \(a)"
        }
        let note = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if !note.isEmpty { lines.append(note) }

        errorMessage = nil
        isWorking = true
        defer { isWorking = false }

        do {
            apply(try await api.addMealDraftMessage(id: draft.id, body: lines.joined(separator: "\n")))
            answers = [:]
            message = ""
        } catch {
            // **選んだものは消さない。** 選び直させない
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "送れない"
        }
    }

    func removeItems(at offsets: IndexSet) {
        // `remove(atOffsets:)` は SwiftUI の拡張で、swift test（macOS のロジックだけ）からは見えない
        for i in offsets.sorted(by: >) where items.indices.contains(i) {
            items.remove(at: i)
        }
    }

    func reload() async {
        do {
            apply(try await api.mealDraft(id: draft.id))
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "読み込めない"
        }
    }

    /// 推定が終わるまで数秒おきに取り直す。**提案か失敗が出たら止まる。**
    ///
    /// 画面を閉じたら止める。`.task` は閉じたときに cancel するので、
    /// 待っている `sleep` が投げたところで抜ける。
    func pollWhileEstimating(every interval: Duration = .seconds(3)) async {
        while draft.status.isEstimating {
            do {
                try await sleep(interval)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await reload()
        }
    }

    /// 文章で直す。**送ると pending に戻り、最初から推定し直す**（ADR-0019）
    func sendMessage() async {
        let body = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, !isWorking else { return }

        errorMessage = nil
        isWorking = true
        defer { isWorking = false }

        do {
            apply(try await api.addMealDraftMessage(id: draft.id, body: body))
            message = ""
        } catch {
            // **入力は消さない。** 打ち直しにさせない
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "送れない"
        }
    }

    /// 直した値で記録する。
    func confirm() async -> Bool {
        guard canConfirm else { return false }

        var out: [MealDraftItem] = []
        for form in items {
            guard let item = form.toItem() else {
                let name = form.name.isEmpty ? "名前の無い品目" : "「\(form.name)」"
                errorMessage = "\(name)の名前か数字を読めない"

                return false
            }
            out.append(item)
        }

        errorMessage = nil
        isWorking = true
        defer { isWorking = false }

        do {
            confirmed = try await api.confirmMealDraft(id: draft.id, items: out)
            isClosed = true

            return true
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "記録できない"

            return false
        }
    }

    func discard() async -> Bool {
        errorMessage = nil
        isWorking = true
        defer { isWorking = false }

        do {
            try await api.discardMealDraft(id: draft.id)
            isClosed = true

            return true
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "破棄できない"

            return false
        }
    }

    /// 取り直した下書きを入れる。
    ///
    /// **入力欄を作り直すのは、提案が変わったときだけ。** 開くたびの取り直しで
    /// 作り直すと、直しかけの数字が消える
    private func apply(_ new: MealAgentDraft) {
        let changed = new.status != draft.status || new.updatedAt != draft.updatedAt
        draft = new
        if changed {
            items = (new.proposal?.items ?? []).map(MealDraftItemForm.init)
            // 提案が変われば質問も変わる。前の質問への選択は持ち越さない
            answers = [:]
        }
    }
}
