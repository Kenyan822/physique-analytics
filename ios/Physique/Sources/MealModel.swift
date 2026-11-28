import Foundation
import Observation

/// 入力中の1件。**数値は文字列のまま持つ。**
/// 数値に直しながら持つと「62.」と打った時点で 62 に丸められ、続きが打てない
struct MealDraft: Sendable, Equatable {
    // **PFC を先頭に置く。** 入力の主目的がこれで、名前と量は後回しでよい（#188）
    var proteinG = ""
    var fatG = ""
    var carbG = ""

    var name = ""
    var qty = ""

    /// 推定結果を下書きにする（#253）。**そのまま保存しない**ので、
    /// 全部を編集できる文字列に移す
    init(estimate e: MealEstimate) {
        name = e.name
        qty = e.qty ?? ""
        proteinG = MealDraft.text(e.proteinG)
        fatG = MealDraft.text(e.fatG)
        carbG = MealDraft.text(e.carbG)
    }

    init() {}

    /// 値が無ければ空欄。0 と「分からない」を混ぜない
    private static func text(_ v: Double?) -> String {
        guard let v else { return "" }

        return v == v.rounded() ? String(Int(v)) : String(v)
    }

    /// **PFC が1つでも入っていれば記録できる。** 名前は任意
    var isEmpty: Bool {
        [proteinG, fatG, carbG, name].allSatisfy {
            $0.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    /// 表示用の kcal（Atwater 4/9/4）。
    ///
    /// **送らない。** サーバが同じ式で計算する（`analytics.KcalFromMacros`）。
    /// 二重に持つと、どちらが正かの判断が要る。ここは打ちながら見えると
    /// 便利、というだけの値
    /// **空欄は 0 とみなす。** 鶏むねの C のように「本当に 0」で空のまま
    /// 済ませる場面が普通にある。全部揃うまで出さないと、爆速入力のつもりが
    /// 「なぜ出ないのか」を考える時間になる。
    ///
    /// ただし**1つも入っていなければ nil**。名前だけの記録に 0 kcal を付けない
    var kcal: Int? {
        let p = number(proteinG), f = number(fatG), c = number(carbG)
        guard p != nil || f != nil || c != nil else { return nil }

        return Int((((p ?? 0) * 4) + ((f ?? 0) * 9) + ((c ?? 0) * 4)).rounded())
    }

    /// 記録用の入力にする。
    ///
    /// **区分も kcal も載せない。** どちらもサーバが導出する。
    /// クライアントごとに答えがずれるのを避けるため（#191）
    func toInput(date: String, at: String) -> MealInput {
        MealInput(
            id: UUID(),
            date: date,
            at: at,
            slot: nil,
            name: text(name),
            qty: text(qty),
            kcal: nil,
            proteinG: number(proteinG),
            fatG: number(fatG),
            carbG: number(carbG),
            source: .manual
        )
    }

    /// **空欄は 0 ではなく未入力。** 0 として送ると
    /// 「食べたが記録が雑」と「0 kcal」が同じになる
    private func number(_ s: String) -> Double? {
        let t = s.trimmingCharacters(in: .whitespaces)

        return t.isEmpty ? nil : Double(t)
    }

    private func text(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespaces)

        return t.isEmpty ? nil : t
    }
}

/// 食事の記録（要件 N-01 / N-02 / N-05）。
@Observable
@MainActor
final class MealModel {
    private(set) var meals: [Meal] = []
    private(set) var suggestions: [MealSuggestion] = []
    private(set) var target: Macros?
    /// 目標を出せない理由。**出せなくても記録は続けられる**
    private(set) var targetsMessage: String?
    private(set) var errorMessage: String?
    private(set) var isWorking = false

    var draft = MealDraft()

    /// 写真から推定している最中（#253）。**押しっぱなしを防ぐ**
    private(set) var estimating = false
    /// 推定の根拠。直すときの手がかりになるので出す
    private(set) var estimateNote: String?

    /// 表示している日。**前日・翌日に移動できる**（#193）
    private(set) var date: String
    /// 「今日」。これより先には進めない。テストで固定するため引数にする
    private let today: String
    private let api: APIClient

    var totals: MealTotals { MealTotals(of: meals) }
    var remaining: Macros? { target.map { totals.remaining(from: $0) } }

    init(
        api: APIClient,
        date: String = JST.dateString(),
        today: String = JST.dateString(),
        // **既定は「位置を使わない」。** 本物は PhysiqueApp が挿す
        // （`HealthSource` と同じ形）。テストが実ファイルを触らずに済む
        location: LocationSource = NoLocation(),
        places: FoodPlaceStore = FoodPlaceStore(url: nil)
    ) {
        self.api = api
        self.date = date
        self.today = today
        self.location = location
        placeStore = places
        self.places = places.load()
    }

    // MARK: - 食品マスタ（要件 N-02 / ADR-0017）

    private(set) var foodItems: [FoodItem] = []
    /// 量の入力中の項目。nil なら誰も選んでいない
    private(set) var pickingFood: FoodItem?
    /// 引数の入力量。**文字列のまま持つ**（#229）。
    /// 数値に直しながら持つと、最後の1桁を消したときに読めなくなって
    /// 直前の値に戻る。「1.」の途中でも丸められる（MealDraft と同じ理由）
    var foodAmountText: [String: String] = [:]

    /// 計算に渡す形。
    ///
    /// **空欄はキーごと渡さない**（#345）。`expand` は渡さなかった引数を
    /// 「登録時の量」として扱うので、0 に落とすと PFC が 0 になってしまう。
    /// **「0 と打った」（今日は入れなかった）とは別物。**
    var foodAmounts: [String: Double] {
        foodAmountText.compactMapValues { Double($0.trimmingCharacters(in: .whitespaces)) }
    }
    /// 登録するときの入力。**いまの記録の入力とは別に持つ** ——
    /// 「これから食べるもの」と「登録しておきたいもの」は必ずしも同じではない
    var foodDraft = MealDraft()

    func loadFoodItems(query: String = "") async {
        let items = (try? await api.foodItems(query: query)) ?? []
        // **サーバの順（よく使う順）を、端末内の場所で並べ替える。**
        // 場所が分からなければそのまま（要件 N-08）
        foodItems = places.order(items, id: \.id, near: here)
    }

    // MARK: - よく行く場所（要件 N-08）

    /// **緯度経度はここから出ない。** サーバにも送らないし、画面にも出さない
    /// （[docs/02-requirements/01-overview.md §4-C](../../../docs/02-requirements/01-overview.md)）
    private let location: LocationSource
    private let placeStore: FoodPlaceStore
    private var places: FoodPlaces
    private var here: Coordinate?

    /// 近い順に並べているか。画面の出し分けに使う
    var nearbyOn: Bool { here != nil }

    /// まだ聞いていないか。**聞いていないときだけ誘う**
    var canOfferNearby: Bool { location.permission != .denied && here == nil }

    /// 近い順を有効にする。**ここで初めて権限を聞く。**
    ///
    /// 開いた瞬間に聞かないのは、この画面が片手で速く触るためのものだから
    /// （#188）。いきなりダイアログで止めるのは筋が悪い。
    func enableNearby() async {
        if location.permission == .notDetermined {
            _ = await location.request()
        }
        here = await location.current()
    }

    /// この場所で使ったことを覚える。**失敗しても入力は済んでいる**
    private func rememberPlace(_ item: FoodItem) {
        guard let here else { return }
        places.record(item.id, at: here)
        placeStore.save(places)
    }

    /// マスタから選ぶ。
    ///
    /// **引数が無ければその場で入力が埋まる**（1タップ）。
    /// あるときは量を聞く —— 既定値のまま確定してもよい（ADR-0017）。
    func pickFood(_ item: FoodItem) {
        // **比例する項目も量を聞く**（#218）。引数が無くても量で結果が変わる
        guard item.needsAmount else {
            apply(item.expand(), from: item)

            return
        }

        pickingFood = item
        // **空で始める**（#345）。登録値が入っていると、打ち直すのにまず消す
        // 手間が要る。登録値は「登録: 30g で P24」として画面に出ている。
        // 空のまま確定すれば `expand` が登録時の量で計算する
        foodAmountText = [:]
    }

    func confirmFoodPick() {
        guard let item = pickingFood else { return }
        apply(item.expand(foodAmounts), from: item)
    }

    func cancelFoodPick() {
        pickingFood = nil
        foodAmountText = [:]
    }

    /// 登録する引数。**数値は文字列のまま持つ**（「30.」で丸められないように）
    var foodComponents: [FoodComponentDraft] = []


    /// 直している項目。**nil なら新規登録**。保存先が PATCH か POST かを決める
    private(set) var editingFoodID: UUID?

    /// 登録画面を開く。**いまの入力があれば初期値に写す**（便宜）。
    /// 空でも構わないし、写したあと書き換えてもよい
    func beginRegisteringFood() {
        editingFoodID = nil
        foodDraft = draft
        // **既定は引数なし**（ADR-0017）。量が変わるものだけ足す
        foodComponents = []
        errorMessage = nil
    }

    /// 登録済みの項目を直す。
    ///
    /// **ADR-0017 で引数を任意にした前提がここ。** 登録時点では量が固定だと
    /// 思っていても、2回目に「毎回違う」と気づくことがある。そのときに
    /// 引数を足せないと、消して作り直すしかなく `usedCount` が戻る。
    func beginEditingFood(_ item: FoodItem) {
        editingFoodID = item.id

        var d = MealDraft()
        d.name = item.name
        d.qty = item.qty ?? ""
        d.proteinG = item.proteinG.map(trim) ?? ""
        d.fatG = item.fatG.map(trim) ?? ""
        d.carbG = item.carbG.map(trim) ?? ""
        foodDraft = d

        foodComponents = item.components.map { FoodComponentDraft($0) }
        errorMessage = nil
    }

    func addFoodComponent() {
        foodComponents.append(FoodComponentDraft())
    }

    /// 「全部」を入れる。**押したら引数は1つだけになる**（#224）。
    /// 合計そのものを表すので、他の引数が残っていると意味が壊れる
    func setCoversAll(_ on: Bool, at index: Int) {
        guard foodComponents.indices.contains(index) else { return }

        if on {
            let kept = foodComponents[index]
            foodComponents = [kept]
            foodComponents[0].coversAll = true
            // 合計そのもの。本体の PFC をそのまま写す
            foodComponents[0].proteinG = foodDraft.proteinG
            foodComponents[0].fatG = foodDraft.fatG
            foodComponents[0].carbG = foodDraft.carbG

            return
        }

        foodComponents[index].coversAll = false
    }

    /// 「全部」の引数に、いまの合計を写す。
    ///
    /// **送る直前に呼ぶ。** 入力中に毎回書き戻すと、合計を打ちかけの
    /// 1文字ごとに引数が動いて落ち着かない
    private func syncCoversAllWithTotal() {
        for i in foodComponents.indices where foodComponents[i].coversAll {
            foodComponents[i].proteinG = foodDraft.proteinG
            foodComponents[i].fatG = foodDraft.fatG
            foodComponents[i].carbG = foodDraft.carbG
        }
    }

    /// 引数の合計が本体を超えていないか。**超えていれば理由を返す**（#224）
    ///
    /// **式を分けてある。** 1つにまとめると型推論が通らなくなる
    private func overTotal(_ components: [FoodItemComponent]) -> String? {
        let totalP = Double(foodDraft.proteinG) ?? 0
        let totalF = Double(foodDraft.fatG) ?? 0
        let totalC = Double(foodDraft.carbG) ?? 0

        var sumP = 0.0, sumF = 0.0, sumC = 0.0
        for c in components {
            sumP += c.proteinG
            sumF += c.fatG
            sumC += c.carbG
        }

        // 浮動小数の誤差で弾かない
        if sumP > totalP + 0.01 { return "P の引数の合計が全体を超えている" }
        if sumF > totalF + 0.01 { return "F の引数の合計が全体を超えている" }
        if sumC > totalC + 0.01 { return "C の引数の合計が全体を超えている" }

        return nil
    }

    func removeFoodComponent(at index: Int) {
        guard foodComponents.indices.contains(index) else { return }
        foodComponents.remove(at: index)
    }

    /// マスタに保存する。**`editingFoodID` があれば上書き、無ければ新規。**
    ///
    /// 上書きで済ませるのは `usedCount` を残すため。消して作り直すと
    /// 並び順が先頭から落ちる。
    func saveFood(name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            errorMessage = "名前を入れる"

            return
        }

        errorMessage = nil
        isWorking = true
        defer { isWorking = false }

        // **「全部」は合計そのもの**（ADR-0017）。送る直前に写し直す。
        //
        // `setCoversAll` でも写しているが、**押した時点の値しか取れない**。
        // 「全部」にしてから PFC を打つのが自然な順なので、そのままだと 0 の
        // まま送られ、固定部 = 合計 − 0 = 合計 になって**量が効かなくなる**（#344）。
        // 合計を下げたときに「引数が合計を超えている」と誤って弾かれもする
        syncCoversAllWithTotal()

        var components: [FoodItemComponent]?
        if !foodComponents.isEmpty {
            var out: [FoodItemComponent] = []
            for d in foodComponents {
                guard let c = d.toComponent() else {
                    errorMessage = d.problem()

                    return
                }
                out.append(c)
            }
            components = out
        }

        // **引数は合計のうちの一部。** 超えていたら送らない（#224）
        if let c = components, let msg = overTotal(c) {
            errorMessage = msg

            return
        }

        let input = FoodItemInput(
            name: trimmed,
            qty: foodDraft.qty.isEmpty ? nil : foodDraft.qty,
            // **本体の PFC は合計**（#224）
            proteinG: Double(foodDraft.proteinG),
            fatG: Double(foodDraft.fatG),
            carbG: Double(foodDraft.carbG),
            components: components
        )

        do {
            if let id = editingFoodID {
                _ = try await api.updateFoodItem(id: id, input)
            } else {
                _ = try await api.createFoodItem(input)
            }
            await loadFoodItems()
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? (editingFoodID == nil ? "登録できない" : "保存できない")
        }
    }

    /// マスタから消す。**サーバ側は論理削除**（ADR-0014）。
    func deleteFood(_ item: FoodItem) async {
        errorMessage = nil
        isWorking = true
        defer { isWorking = false }

        do {
            try await api.deleteFoodItem(id: item.id)
            await loadFoodItems()
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "削除できない"
        }
    }

    /// 展開した結果を入力欄に入れ、使った回数を増やす。
    private func apply(_ macros: Macros, from item: FoodItem) {
        draft.proteinG = trim(macros.proteinG)
        draft.fatG = trim(macros.fatG)
        draft.carbG = trim(macros.carbG)
        if draft.name.isEmpty { draft.name = item.name }
        // **登録時ではなく選んだときに覚える。** 登録は家でまとめてやることが
        // あるが、選ぶのは食べる場所（要件 N-08）
        rememberPlace(item)
        cancelFoodPick()

        // **次回から上位に出す。** 失敗しても入力は済んでいるので握る
        Task { try? await api.markFoodItemUsed(id: item.id) }
    }

    // MARK: - 目標を手で決める（#195）

    /// 手動目標の入力。**PFC だけ**（kcal は計算される）
    var manualDraft = MealDraft()
    /// いまの目標が手で決めた値か。画面でそう見せるため
    private(set) var targetIsManual = false

    func loadManualTarget() async {
        guard let t = try? await api.manualTargets() else { return }

        var d = MealDraft()
        d.proteinG = trim(t.proteinG)
        d.fatG = trim(t.fatG)
        d.carbG = trim(t.carbG)
        manualDraft = d
    }

    func saveManualTarget() async {
        // **PFC は3つで1組。** 1つ欠けた目標は意味を成さない
        guard let p = Double(manualDraft.proteinG.trimmingCharacters(in: .whitespaces)),
              let f = Double(manualDraft.fatG.trimmingCharacters(in: .whitespaces)),
              let c = Double(manualDraft.carbG.trimmingCharacters(in: .whitespaces)) else {
            errorMessage = "P・F・C を3つとも入れる"

            return
        }

        errorMessage = nil
        isWorking = true
        defer { isWorking = false }

        do {
            _ = try await api.putManualTargets(
                ManualTargets(proteinG: p, fatG: f, carbG: c, kcal: nil))
            await reloadTargets()
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "目標を保存できない"
        }
    }

    /// 手動目標を消す。自動計算（A-02）に戻る
    func clearManualTarget() async {
        isWorking = true
        defer { isWorking = false }

        do {
            try await api.deleteManualTargets()
            manualDraft = MealDraft()
            await reloadTargets()
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "目標を消せない"
        }
    }

    // MARK: - 記録を直す（#193）

    /// 開いている行。nil なら誰も開いていない
    private(set) var editingID: UUID?
    var editDraft = MealDraft()
    /// 編集中の時刻 "HH:MM"。**空なら時刻を消す**
    var editTime = ""

    /// 行を開く。**いまの値を入れておく** —— 直したいのは一部なので、
    /// 空から打ち直させない
    func beginEditing(_ meal: Meal) {
        editingID = meal.id
        editTime = meal.at ?? ""
        errorMessage = nil

        var d = MealDraft()
        d.name = meal.name ?? ""
        d.qty = meal.qty ?? ""
        // **0 を空欄にしない。** 「0 と記録した」と「入れていない」は別
        d.proteinG = meal.proteinG.map { trim($0) } ?? ""
        d.fatG = meal.fatG.map { trim($0) } ?? ""
        d.carbG = meal.carbG.map { trim($0) } ?? ""
        editDraft = d
    }

    func cancelEditing() {
        editingID = nil
        editDraft = MealDraft()
        editTime = ""
    }

    func saveEdit() async {
        guard let id = editingID else { return }
        errorMessage = nil
        isWorking = true
        defer { isWorking = false }

        var input = editDraft.toInput(date: date, at: editTime)
        // 新規記録と違い、id はサーバ側のものを使う（採番し直さない）
        input.id = nil

        do {
            let updated = try await api.updateMeal(id: id, input)
            if let i = meals.firstIndex(where: { $0.id == id }) {
                meals[i] = updated
            }
            // 時刻を直すと並び順が変わる
            meals.sort { ($0.at ?? "~") < ($1.at ?? "~") }
            cancelEditing()
        } catch {
            // **閉じない。** 閉じると打ち直しになる
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "直せない"
        }
    }

    // MARK: - 日付の行き来（#193）

    /// `9/19(土)` の形。
    var dateLabel: String { JST.displayString(from: date) }

    /// **今日より先には進めない。** 記録できない日を開いても意味が無い
    var canGoNext: Bool { date < today }

    func goToPreviousDay() {
        move(to: JST.shift(date, days: -1))
    }

    func goToNextDay() {
        guard canGoNext else { return }
        move(to: JST.shift(date, days: 1))
    }

    /// 日付を選び直す。未来を選んだら今日に丸める
    func goTo(_ newDate: String) {
        move(to: min(newDate, today))
    }

    private func move(to newDate: String) {
        guard newDate != date else { return }
        date = newDate
        // 前の日の記録が残ったまま見えないよう、先に空にする
        meals = []
        target = nil
        targetsMessage = nil
    }

    func load() async {
        isWorking = true
        defer { isWorking = false }

        do {
            meals = try await api.listMeals(from: date, to: date)
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "読み込めない"

            return
        }

        // **目標は取れなくてもよい。** フェーズ未登録だと 422 になるが、
        // ここで止めると記録そのものができなくなる
        await reloadTargets()
    }

    /// 目標を取り直す。**目標は取れなくてもよい** —— フェーズも手動目標も
    /// 無いと 422 になるが、ここで止めると記録そのものができなくなる
    private func reloadTargets() async {
        do {
            let t = try await api.dailyTargets(date: date)
            target = t.target
            targetIsManual = t.targetSource == "manual"
            targetsMessage = t.target == nil ? t.note : nil
        } catch let e as APIError {
            target = nil
            targetIsManual = false
            targetsMessage = e.errorDescription
        } catch {
            target = nil
            targetIsManual = false
        }
    }

    /// 過去の記録から候補を引く（要件 N-02）。
    func loadSuggestions(query: String) async {
        suggestions = (try? await api.mealSuggestions(query: query)) ?? []
    }

    /// 候補を選ぶ。**選んだ時点で入力が終わる**のが狙い
    func pick(_ s: MealSuggestion) {
        draft.name = s.name
        draft.qty = s.qty ?? ""
        // kcal は入れない。PFC から計算される
        draft.proteinG = s.proteinG.map { trim($0) } ?? ""
        draft.fatG = s.fatG.map { trim($0) } ?? ""
        draft.carbG = s.carbG.map { trim($0) } ?? ""
        suggestions = []
    }

    /// 写真から PFC を推定して下書きに入れる（要件 N-06 / #253）。
    ///
    /// **そのまま保存しない。** 下書きに入れるだけで、確認してから記録する。
    /// 鍵が未設定なら 503 が返る —— 黙って失敗させず、理由を出す
    func estimate(image: Data, note: String) async {
        estimating = true
        defer { estimating = false }

        do {
            let e = try await api.estimateMeal(image: image, note: note)
            draft = MealDraft(estimate: e)
            estimateNote = e.note
        } catch {
            // **やめたときは何も出さない。** 自分で止めたのに
            // 「キャンセルされました」と出るのは雑音（#321）
            guard !isCancellation(error) else { return }

            estimateNote = nil
            errorMessage = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// リセットで消した下書き。**取り消せるように持つ**（#320）。
    private var undoableDraft: MealDraft?

    /// 消すものがあるか。**空のときは押せないようにする。**
    /// 押せて何も起きないと、壊れているように見える
    var canResetDraft: Bool { !draft.isEmpty }

    /// 取り消せるか。
    ///
    /// **打ち直したあとは出さない。** そこで戻すと、打った内容が消える。
    var canUndoReset: Bool { undoableDraft != nil && draft.isEmpty }

    /// 入力を途中でやり直す（#320）。
    ///
    /// 消すのは**下書きだけ**。記録済みの行は触らない。
    func resetDraft() {
        guard !draft.isEmpty else { return }

        undoableDraft = draft
        draft = MealDraft()
        estimateNote = nil
    }

    /// リセットを取り消す。
    func undoResetDraft() {
        guard let d = undoableDraft else { return }

        draft = d
        undoableDraft = nil
    }

    /// 自分で止めたか。
    ///
    /// `URLSession` は中断を `URLError.cancelled` で返す。Swift の
    /// `CancellationError` とは別物なので、両方を見る
    private func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if case .transport(let e) = error as? APIError,
           (e as? URLError)?.code == .cancelled { return true }

        return (error as? URLError)?.code == .cancelled
    }

    /// 推定をやめる（#321）。
    ///
    /// **走っている通信は呼び出し側が cancel する。** ここでは画面の状態だけ戻す。
    /// 通信が詰まったときに、解析中の表示に閉じ込めないため。
    func cancelEstimate() {
        estimating = false
        estimateNote = nil
    }

    func record() async {
        guard !draft.isEmpty else { return }
        errorMessage = nil
        isWorking = true
        defer { isWorking = false }

        do {
            // **時刻はここで決める。** 記録ボタンを押した時刻が「食べた時刻」
            let created = try await api.createMeal(
                draft.toInput(date: date, at: JST.timeString()))
            meals.append(created)
            // 記録したら、それ以前のリセットは取り消せない
            undoableDraft = nil
            // 続けて入れられるよう空に戻す。区分は据え置き
            draft = MealDraft()
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "記録できない"
        }
    }

    // MARK: - ざっくり入力（要件 N-01 / #261）

    /// 食事の量（#262）。**kcal は本人にも分からない。** 答えられる単位で聞く
    enum RoughMealSize: String, CaseIterable, Sendable {
        case none, light, normal, heavy

        var label: String {
            switch self {
            case .none: "なし"
            case .light: "軽め"
            case .normal: "普通"
            case .heavy: "がっつり"
            }
        }

        var kcal: Int {
            switch self {
            case .none: 0
            case .light: 300
            case .normal: 600
            case .heavy: 900
            }
        }
    }

    /// 酒1杯あたり。**ビール中ジョッキ / ハイボール / 日本酒1合**が概ねこのあたり。
    /// どう決めても外れるので、**計算結果を手で直せる**ことの方を大事にする
    static let kcalPerDrink = 150

    /// 飲んだ杯数
    var roughDrinks = 0 {
        didSet { roughKcal = String(estimatedRoughKcal) }
    }

    /// 食べた量
    var roughMealSize: RoughMealSize = .none {
        didSet { roughKcal = String(estimatedRoughKcal) }
    }

    /// 杯数と食事の量から出した kcal
    var estimatedRoughKcal: Int {
        roughDrinks * Self.kcalPerDrink + roughMealSize.kcal
    }

    /// 送る kcal。**計算結果が入るが、手で直せる**
    var roughKcal = "0"

    func bumpDrinks(_ delta: Int) {
        roughDrinks = max(0, roughDrinks + delta)
    }

    /// kcal だけで記録する。
    ///
    /// **PFC を送らない。** サーバが P 20% / F 30% / C 50% で按分する（#252）。
    /// 1品ずつ記録できない日に、欠測にしないための入口。精度より記録が残ることを優先
    func recordRough() async {
        guard let kcal = Int(roughKcal.trimmingCharacters(in: .whitespaces)), kcal > 0 else {
            errorMessage = "飲んだ杯数か食べた量を入れる"

            return
        }
        errorMessage = nil
        isWorking = true
        defer { isWorking = false }

        do {
            let created = try await api.createMeal(MealInput(
                date: date, at: JST.timeString(), kcal: kcal, source: .rough))
            meals.append(created)
            roughDrinks = 0
            roughMealSize = .none
            roughKcal = "0"
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "記録できない"
        }
    }

    func delete(_ meal: Meal) async {
        do {
            try await api.deleteMeal(id: meal.id)
            meals.removeAll { $0.id == meal.id }
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "消せない"
        }
    }

    /// 62.0 を "62" にする。末尾の .0 は入力欄で邪魔
    private func trim(_ v: Double) -> String { numberText(v) }
}
