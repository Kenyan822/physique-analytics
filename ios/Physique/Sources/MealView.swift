import PhotosUI
import SwiftUI

/// 食事の記録（要件 N-01 / N-02 / N-05）。
///
/// **食事の直後や移動中に片手で触る。** 過去の記録から選べば入力が終わるのが
/// 一番速い経路で、手打ちはその次。
struct MealView: View {
    /// 推移グラフに渡すために持つ。**MealModel の api は private なので使えない**
    private let api: APIClient
    @State private var model: MealModel
    @State private var pickingDate = false
    @State private var editingTarget = false
    @State private var showingFoodList = false
    /// 登録・編集画面を出しているか。**シートではなく push する**（#217）
    @State private var registeringFood: FoodEditorRoute?
    @State private var newFoodName = ""

    /// 行き先は1つだけ。新規と編集の出し分けは `model.editingFoodID` が持つ
    private enum FoodEditorRoute: Hashable { case editor }

    /// 写真から推定する流れ（#321）。
    ///
    /// **補足と解析中を1枚のシートで出し分ける。** 別々のモーダルにすると、
    /// 補足シートを閉じるのと解析中を出すのが同じ瞬間になり、
    /// SwiftUI が後から出す方を黙って捨てる（実機で解析中が出なかった）。
    private enum PhotoFlow {
        /// 補足を書いている。写真を持ったまま待つ
        case note(Data)
        /// 解析中。**閉じられないようにする**
        case estimating
    }
    @FocusState private var focus: Field?
    /// 写真を選んでいる（#253）
    @State private var pickingPhoto = false
    @State private var photo: PhotosPickerItem?
    /// カメラで撮っている（#321）
    @State private var capturing = false
    /// 写真から推定する流れ。**1枚のシートで出し分ける**（#321）
    @State private var photoFlow: PhotoFlow?
    /// 写真に添える自然言語の補足。**量を添えると精度が大きく上がる**
    @State private var photoNote = ""
    /// 解析中に止めるため、走っている処理を持つ
    @State private var estimateTask: Task<Void, Never>?
    /// ざっくり入力（#261）。**シートにする** —— 入力セクションに行を足すと
    /// 記録ボタンがキーボードの下に落ちる（#202 / #253）
    @State private var enteringRough = false

    /// 写真をエージェントに渡す流れ（要件 N-06 / ADR-0019）。**主の導線。**
    /// 推定は約1分かかるので、送ったら閉じて確認待ちの一覧で受け取る
    @State private var drafts: MealDraftsModel
    @State private var composingDraft = false
    @State private var showingDrafts = false
    private let location: LocationSource
    private let placeSearch: PlaceSearch
    @Environment(\.scenePhase) private var scenePhase

    /// 入力欄の並び。**キーボードの「次へ」がこの順に送る**
    private enum Field: Int, CaseIterable {
        case protein, fat, carb, draftName
        case editP, editF, editC, editName, editQty
    }

    init(
        api: APIClient, location: LocationSource = NoLocation(),
        placeSearch: PlaceSearch = NoPlaceSearch()
    ) {
        self.api = api
        self.location = location
        self.placeSearch = placeSearch
        _model = State(initialValue: MealModel(
            api: api, location: location, places: FoodPlaceStore()
        ))
        _drafts = State(initialValue: MealDraftsModel(api: api))
    }

    var body: some View {
        NavigationStack {
            Form {
                summary
                input
                recorded
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { dateNav }
                // **撮る口と受け取る口を左に並べる**（N-06 / ADR-0019）。
                // Form に行を足さない（#202）。ツールバーなら行数に影響しない
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        focus = nil
                        composingDraft = true
                    } label: {
                        Image(systemName: "camera")
                    }
                    .accessibilityLabel("食事を撮って送る")
                    .accessibilityIdentifier("newMealDraft")
                }
                ToolbarItem(placement: .topBarLeading) { draftsButton }
                ToolbarItem(placement: .topBarTrailing) { unknownMacrosMenu }
                // 推移を見る口（要件 N-05 / #308）。体組成と同じ位置に置く
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        MealChartView(api: api)
                    } label: {
                        Image(systemName: "chart.xyaxis.line")
                    }
                    .accessibilityIdentifier("mealChart")
                }
            }
            .dismissesKeyboardOnTap()
            .keyboardFocusBar(
                focus: $focus, order: Field.allCases,
                // **キーボードの上から記録できる。** 打ってそのまま押せる形が
                // この画面の狙いに合う（#202）
                action: model.draft.isEmpty ? nil
                    : ("記録", { Task { await model.record() } })
            )
            .sheet(isPresented: $editingTarget) {
                targetSheet
            }
            .sheet(isPresented: $showingFoodList) {
                foodListSheet
            }
            // 量を聞くのは引数つきの項目だけ（ADR-0017）
            .sheet(isPresented: Binding(
                get: { model.pickingFood != nil },
                set: { if !$0 { model.cancelFoodPick() } }
            )) {
                foodAmountSheet
            }
            // **.task(id:) は表示時にも走る。** 素の .task と併用すると
            // 開くたびに2回読みに行く
            .task(id: model.date) { await model.load() }
            .task { await model.loadManualTarget() }
            .task { await model.loadFoodItems() }
            .refreshable { await model.load() }
            // **カメラではなくライブラリから選ぶ。** 撮影は標準の UI に任せる
            .photosPicker(isPresented: $pickingPhoto, selection: $photo, matching: .images)
            .sheet(isPresented: $enteringRough) { roughSheet }
            .sheet(isPresented: $composingDraft) {
                MealDraftComposeSheet(
                    api: api, location: location, search: placeSearch,
                    // **撮って閉じるだけにする。** 開いたらすぐカメラ
                    opensCamera: true,
                    onSent: { drafts.didSend($0) }
                )
            }
            .sheet(isPresented: $showingDrafts) {
                MealDraftListSheet(
                    api: api, drafts: drafts,
                    // 記録した日が今開いている日とは限らないが、取り直して損は無い
                    onConfirmed: { Task { await model.load() } },
                    onManual: {
                        showingDrafts = false
                        focus = .protein
                    }
                )
            }
            // **プッシュ通知が使えない**（ADR-0019）。開いたとき・戻ったときに取り直す
            .task { await drafts.refresh() }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task { await drafts.refresh() }
            }
            .fullScreenCover(isPresented: $capturing) {
                CameraPicker { data in
                    capturing = false
                    if let data { startNote(with: data) }
                }
                .ignoresSafeArea()
            }
            // **写真を選んだらすぐ送らない。** 補足を書いてもらう（#321）。
            // 解析中も同じシートのまま中身だけ差し替える
            .sheet(isPresented: Binding(
                get: { photoFlow != nil },
                set: { if !$0 { cancelPhotoFlow() } }
            )) {
                photoSheet
            }
            .onChange(of: photo) { _, item in
                guard let item else { return }
                Task {
                    defer { photo = nil }
                    guard let data = try? await item.loadTransferable(type: Data.self) else {
                        return
                    }
                    startNote(with: data)
                }
            }
        }
    }

    /// 写真を受け取ったら、補足を書く画面に進む（#321）。
    private func startNote(with data: Data) {
        // 入力中の量があれば初期値にする。無ければ空
        photoNote = model.draft.qty
        photoFlow = .note(data)
    }

    /// 写真からの推定をやめる。**走っている通信も止める**（#321）
    private func cancelPhotoFlow() {
        estimateTask?.cancel()
        estimateTask = nil
        model.cancelEstimate()
        photoFlow = nil
    }

    /// 補足と解析中を1枚で出し分ける（#321）。
    ///
    /// **NavigationStack ごと入れ替えない。** 中身だけ差し替える。
    /// 裸の VStack をシートに置くと高さの箱が決まらず、ボタンが
    /// 画面の下にはみ出して押せなかった（UI テストが検出した）。
    private var photoSheet: some View {
        NavigationStack {
            Form {
                if isEstimating {
                    estimatingSections
                } else {
                    noteSections
                }
            }
            .navigationTitle("写真から推定")
            .navigationBarTitleDisplayMode(.inline)
            // **閉じる口が要る。** 文字を打つと改行キーになり、
            // 狭いシートではスクロールでも降ろせない
            .keyboardDoneButton()
            .toolbar {
                // 解析中のやめるは中身の側に置く。ここに出すと2つになる
                if !isEstimating {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("やめる") { photoFlow = nil }
                    }
                }
            }
        }
        .presentationDetents([.medium])
        // **解析中は下に引いて閉じられないようにする。** 閉じると裏が触れる。
        // やめるのはボタンからだけにする
        .interactiveDismissDisabled(isEstimating)
    }

    private var isEstimating: Bool {
        if case .estimating = photoFlow { return true }

        return false
    }

    /// 写真に添える補足（#321）。
    ///
    /// **量を添えると精度が大きく上がる。** 写真だけでは食器の大きさが
    /// 分からず、量を推定しにくい（要件 N-06）。
    @ViewBuilder
    private var noteSections: some View {
        Section {
            TextField(
                "鶏むね200g、白米は丼で300gくらい",
                text: $photoNote, axis: .vertical
            )
            .lineLimit(3...6)
            .accessibilityIdentifier("photoNote")
        } header: {
            Text("補足（任意）")
        } footer: {
            Text("量や調理法を書くと精度が大きく上がる。写真だけでは食器の大きさが分からない")
        }

        Section {
            Button("推定する") { runEstimate() }
                .accessibilityIdentifier("runEstimate")
        }
    }

    /// 解析中に出す（#321）。**他の操作をさせない。**
    ///
    /// 待っている間に別の画面を触って戻ると、何が起きているか分からなくなる。
    /// ただし**止める口は残す。** 通信が詰まったときに閉じ込めない。
    @ViewBuilder
    private var estimatingSections: some View {
        Section {
            HStack(spacing: 12) {
                ProgressView()
                VStack(alignment: .leading, spacing: 2) {
                    Text("写真から推定しています")
                        // **スタックに付けても引けない。** Text に付ける（#319 と同じ）
                        .accessibilityIdentifier("estimatingCover")
                    Text("10秒ほどかかります")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }

        Section {
            Button("やめる", role: .destructive) { cancelPhotoFlow() }
                .accessibilityIdentifier("cancelEstimate")
        }
    }

    private func runEstimate() {
        guard case .note(let image) = photoFlow else { return }

        // **シートは閉じない。** 中身を解析中に差し替える（#321）
        photoFlow = .estimating

        // **送る前に縮める。** 大きい画像は精度を上げず、時間とトークンだけ増える
        let note = photoNote
        estimateTask = Task {
            await model.estimate(image: downscaleForEstimate(image), note: note)
            estimateTask = nil
            // やめたあとに戻ってきても、もう閉じている
            photoFlow = nil
        }
    }

    /// 確認待ちの一覧を開く口。**見に行く必要がある件数をバッジで出す**（N-06）。
    ///
    /// 推定中のものは数えない。開いても「推定中」しか出ない
    private var draftsButton: some View {
        Button {
            focus = nil
            showingDrafts = true
        } label: {
            Image(systemName: drafts.estimatingCount > 0 ? "tray.and.arrow.down" : "tray")
                .overlay(alignment: .topTrailing) {
                    if drafts.readyCount > 0 {
                        Text("\(drafts.readyCount)")
                            .font(.caption2.bold()).monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .background(Color.red, in: Capsule())
                            .offset(x: 8, y: -6)
                    }
                }
        }
        .accessibilityLabel("確認待ち")
        .accessibilityValue(drafts.readyCount > 0 ? "\(drafts.readyCount)件" : "")
        .accessibilityIdentifier("openMealDrafts")
    }

    /// PFC が分からないときの入口（#262）。
    ///
    /// **Form に行を足さない。** 入力欄の近くに足すと記録ボタンが、
    /// 下に足すとこれ自体が画面外に落ちる。どちらも実機と UI テストで踏んだ（#202）。
    /// ツールバーなら行数に影響しない
    private var unknownMacrosMenu: some View {
        Menu {
            // **その場で撮れるようにする**（#321）。
            // シミュレータにはカメラが無いので出さない
            if cameraIsAvailable {
                Button {
                    focus = nil
                    capturing = true
                } label: {
                    Label("カメラで撮る", systemImage: "camera")
                }
                .disabled(model.estimating)
                .accessibilityIdentifier("estimateFromCamera")
            }

            Button {
                focus = nil
                pickingPhoto = true
            } label: {
                Label("写真から選ぶ", systemImage: "photo")
            }
            .disabled(model.estimating)
            .accessibilityIdentifier("estimateFromPhoto")

            Button {
                focus = nil
                enteringRough = true
            } label: {
                Label("飲み会などをざっくり", systemImage: "wineglass")
            }
            .accessibilityIdentifier("enterRough")

            // 途中でやり直す（#320）。
            //
            // **Form の中に置かない。** 記録ボタンはキーボードの下にあり、
            // 打っている最中は押せない（記録はキーボード上のバーから押す）。
            // やり直したくなるのは打っている最中なので、ツールバーに置く
            Divider()

            Button(role: .destructive) {
                focus = nil
                model.resetDraft()
            } label: {
                Label("入力をリセット", systemImage: "arrow.counterclockwise")
            }
            .disabled(!model.canResetDraft || model.isWorking)
            .accessibilityIdentifier("resetDraft")

            #if DEBUG
            // **UI テスト専用。** 写真を選ぶ画面はシステムの UI で自動化できないが、
            // 補足シートの「推定する」はキーボードの下に落ちやすい場所なので
            // （#202 と同じ事故）、そこだけは見ておきたい
            if UITestSupport.isActive {
                Button("テスト用の写真") { startNote(with: Data([0xFF, 0xD8, 0xFF])) }
                    .accessibilityIdentifier("estimateFromStubPhoto")
            }
            #endif
        } label: {
            if model.estimating {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: "sparkles")
            }
        }
        .accessibilityIdentifier("unknownMacros")
    }

    /// ざっくり入力（要件 N-01 / #261 / #262）。
    ///
    /// **kcal を直接聞かない。** 飲み会の kcal は本人にも分からない。
    /// 答えられるのは「何をどれだけ飲み食いしたか」の方
    private var roughSheet: some View {
        NavigationStack {
            Form {
                Section("飲んだ") {
                    Stepper(value: Binding(
                        get: { model.roughDrinks },
                        set: { model.roughDrinks = max(0, $0) }
                    ), in: 0...30) {
                        HStack {
                            Text("お酒")
                            Spacer()
                            Text("\(model.roughDrinks) 杯").monospacedDigit()
                        }
                    }
                    .accessibilityIdentifier("roughDrinks")
                }

                Section("食べた") {
                    Picker("量", selection: $model.roughMealSize) {
                        ForEach(MealModel.RoughMealSize.allCases, id: \.self) { size in
                            Text(size.label).tag(size)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("roughMealSize")
                }

                Section {
                    LabeledContent("だいたい") {
                        HStack(spacing: 4) {
                            TextField("0", text: $model.roughKcal)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .accessibilityIdentifier("roughKcal")
                            Text("kcal").foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("お酒1杯を \(MealModel.kcalPerDrink)kcal として計算している。"
                         + "**違うと思ったら直していい。** PFC は P20% / F30% / C50% "
                         + "で振り分けて記録し、あとから直せる")
                }

                Section {
                    Button {
                        Task {
                            await model.recordRough()
                            if model.errorMessage == nil { enteringRough = false }
                        }
                    } label: {
                        Text(model.isWorking ? "記録中…" : "記録")
                            .bold().frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isWorking)
                    .accessibilityIdentifier("recordRough")

                    if let e = model.errorMessage {
                        Text(e).font(.caption).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("ざっくり記録")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { enteringRough = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - 食品マスタ（#209）

    /// マスタの一覧。**よく使う順**に出る。
    private var foodListSheet: some View {
        NavigationStack {
            List {
                if model.foodItems.isEmpty {
                    Text("まだ何も登録していない。よく食べるものを登録すると、次から選ぶだけで入る")
                        .font(.caption).foregroundStyle(.secondary)
                }

                nearbyRow

                ForEach(model.foodItems) { item in
                    Button {
                        showingFoodList = false
                        model.pickFood(item)
                    } label: {
                        foodRow(item)
                    }
                    .buttonStyle(.plain)
                    // **名前では引けない。** ラベルが行の中身（名前・kcal・PFC）を
                    // 繋いだ1つの文字列になるので、UI テストは識別子で取る
                    .accessibilityIdentifier("foodRow")
                    // **タップは「選ぶ」のまま。** 直すのはスワイプに寄せる。
                    // 記録の一覧が既にスワイプ削除なので操作が揃う（#211）
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            Task { await model.deleteFood(item) }
                        } label: {
                            Label("消す", systemImage: "trash")
                        }

                        Button {
                            model.beginEditingFood(item)
                            newFoodName = item.name
                            registeringFood = .editor
                        } label: {
                            Label("直す", systemImage: "pencil")
                        }
                        .tint(.blue)
                        .accessibilityIdentifier("editFood")
                    }
                }
            }
            .navigationTitle("マスタから選ぶ")
            .navigationBarTitleDisplayMode(.inline)
            // **シートを重ねない。この一覧の上に push する。**
            //
            // 以前はここに `.sheet` を付けていたが、登録画面で
            // `model` を触ると両方閉じた（#217）。入れ子のシートは
            // 親の body が作り直されると剥がれる。push なら
            // NavigationStack が経路を持つので、再描画で消えない
            .navigationDestination(item: $registeringFood) { _ in
                foodEditorScreen
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { showingFoodList = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    // **いまの入力に縛らない。** 「これから食べるもの」と
                    // 「登録しておきたいもの」は必ずしも同じではない。
                    // 入力があれば初期値に写すだけ
                    Button("登録") {
                        newFoodName = model.draft.name
                        model.beginRegisteringFood()
                        registeringFood = .editor
                    }
                    .accessibilityIdentifier("openFoodRegister")
                }
            }
        }
    }

    /// 近い順に並べる（要件 N-08）。
    ///
    /// **開いた瞬間には権限を聞かない。** この画面は片手で速く触るためのもの
    /// なので、いきなりダイアログで止めない。押したときに初めて聞く。
    @ViewBuilder
    private var nearbyRow: some View {
        if model.nearbyOn {
            Label("この場所でよく食べるものが上に出ている", systemImage: "location.fill")
                .font(.caption).foregroundStyle(.secondary)
        } else if model.canOfferNearby {
            Button {
                Task {
                    await model.enableNearby()
                    await model.loadFoodItems()
                }
            } label: {
                Label("近い順に並べる", systemImage: "location")
                    .font(.callout)
            }
            .accessibilityIdentifier("enableNearby")
        }
    }

    private func foodRow(_ item: FoodItem) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(item.name)
                if item.hasComponents {
                    // 選んだあと量を聞く、と分かるようにする
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
                Spacer()
                Text("\(item.expand().kcal) kcal")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }

            let m = item.expand()
            HStack(spacing: 8) {
                Macro(label: "P", value: m.proteinG)
                Macro(label: "F", value: m.fatG)
                Macro(label: "C", value: m.carbG)
                if let qty = item.qty {
                    Text(qty).font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
        .contentShape(Rectangle())
    }

    /// 引数つきの項目の量を聞く。**既定値のまま確定してよい。**
    @ViewBuilder
    private var foodAmountSheet: some View {
        if let item = model.pickingFood {
            NavigationStack {
                Form {
                    Section {
                        ForEach(item.components) { c in
                            LabeledContent(c.name) {
                                HStack(spacing: 4) {
                                    // **文字列で持つ**（#229）。数値に直しながら
                                    // 持つと最後の1桁を消せない
                                    TextField(
                                        "",
                                        text: Binding(
                                            get: { model.foodAmountText[c.name] ?? "" },
                                            set: { model.foodAmountText[c.name] = $0 }
                                        )
                                    )
                                    .keyboardType(.decimalPad)
                                    .multilineTextAlignment(.trailing)
                                    .monospacedDigit()
                                    .accessibilityIdentifier("componentAmount")
                                    Text(c.unit).font(.caption).foregroundStyle(.secondary)
                                }
                            }

                            // **どう登録したかを添える**（#230）。
                            // 基準が見えないと、いくつに直せばいいか決められない
                            Text(registered(c))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    } footer: {
                        if item.hasComponents {
                            Text("入れた量に比例して計算する")
                        }
                    }

                    Section("この量での PFC") {
                        let m = item.expand(model.foodAmounts)
                        LabeledContent("カロリー") {
                            Text("\(m.kcal) kcal").monospacedDigit()
                        }
                        HStack(spacing: 12) {
                            Macro(label: "P", value: m.proteinG)
                            Macro(label: "F", value: m.fatG)
                            Macro(label: "C", value: m.carbG)
                        }
                    }
                }
                .navigationTitle(item.name)
                .navigationBarTitleDisplayMode(.inline)
                .dismissesKeyboardOnTap()
                .keyboardDoneButton()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("やめる") { model.cancelFoodPick() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("入れる") { model.confirmFoodPick() }
                            .accessibilityIdentifier("confirmFoodPick")
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }

    /// 引数をどう登録したか。「30g で P24 F1.5 C2」の形（#230）
    private func registered(_ c: FoodItemComponent) -> String {
        let macros = [("P", c.proteinG), ("F", c.fatG), ("C", c.carbG)]
            .filter { $0.1 > 0 }
            .map { "\($0.0)\(trimmed($0.1))" }
            .joined(separator: " ")

        let base = "登録: \(trimmed(c.amount))\(c.unit)"

        return macros.isEmpty ? base : "\(base) で \(macros)"
    }

    /// 基準量の説明文。「30g あたり」のように出す
    private func c(_ item: FoodItem) -> String {
        item.components
            .map { "\(trimmed($0.amount))\($0.unit)" }
            .joined(separator: " / ")
    }

    private func trimmed(_ v: Double) -> String { numberText(v) }

    /// 登録・編集画面を出す。**`FoodEditorScreen` に渡すだけ。**
    private var foodEditorScreen: some View {
        FoodEditorScreen(model: model, name: $newFoodName) {
            registeringFood = nil
            newFoodName = ""
        }
    }


    // MARK: - 日付（#193）

    /// **中央上部に置く。** 左右で1日ずつ、タップで任意の日へ。
    private var dateNav: some View {
        HStack(spacing: 8) {
            Button { model.goToPreviousDay() } label: { Image(systemName: "chevron.left") }

            Button { pickingDate = true } label: {
                Text(model.dateLabel).font(.headline)
            }
            .buttonStyle(.plain)

            // **未来には進めない。** 記録できない日を開いても意味が無い
            Button { model.goToNextDay() } label: { Image(systemName: "chevron.right") }
                .disabled(!model.canGoNext)
        }
        // **シートで出す。** popover は iPhone だと幅が詰まって
        // カレンダーが読めない大きさになる
        .sheet(isPresented: $pickingDate) {
            NavigationStack {
                DatePicker(
                    "日付", selection: pickedDate,
                    in: ...Date(), displayedComponents: .date
                )
                .datePickerStyle(.graphical)
                .padding(.horizontal)
                .navigationTitle("日付を選ぶ")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("閉じる") { pickingDate = false }
                    }
                }
            }
            // カレンダーが入る高さだけ出す。全画面にしない
            .presentationDetents([.medium])
        }
    }

    /// 編集中の時刻。モデルは "HH:MM" の文字列で持っているので載せ替える。
    ///
    /// **空だったら今の時刻から始める。** ホイールに「未設定」は無いので、
    /// 開いた時点で何らかの値が要る
    private var editTime: Binding<Date> {
        Binding(
            get: { JST.time(from: model.editTime) ?? Date() },
            set: { model.editTime = JST.timeString(from: $0) }
        )
    }

    /// `DatePicker` は `Date` を要求するが、モデルは JST の文字列で持っている
    private var pickedDate: Binding<Date> {
        Binding(
            get: { JST.date(from: model.date) ?? Date() },
            set: { model.goTo(JST.dateString(from: $0)); pickingDate = false }
        )
    }

    // MARK: - 目標（#195）

    /// **自動計算に任せるか、自分で決めるか。** 体重トレンドから逆算する
    /// 仕組み（A-02）はあるが、フェーズを登録するまで何も出ない
    private var targetSheet: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        Num(label: "P", text: $model.manualDraft.proteinG)
                            .accessibilityIdentifier("targetP")
                        Num(label: "F", text: $model.manualDraft.fatG)
                            .accessibilityIdentifier("targetF")
                        Num(label: "C", text: $model.manualDraft.carbG)
                            .accessibilityIdentifier("targetC")
                    }
                    LabeledContent("カロリー") {
                        Text(model.manualDraft.kcal.map { "\($0) kcal" } ?? "— kcal")
                            .monospacedDigit()
                            .foregroundStyle(model.manualDraft.kcal == nil ? .tertiary : .primary)
                    }
                } header: {
                    Text("1日の目標")
                } footer: {
                    Text(model.targetIsManual
                         ? "この値を使っている。消すと体重トレンドからの自動計算に戻る"
                         : "入れるとこの値が使われる。空のままなら体重トレンドから自動で決まる")
                }

                if let e = model.errorMessage {
                    ErrorNote(e)
                }

                if model.targetIsManual {
                    Section {
                        Button("自動計算に戻す", role: .destructive) {
                            Task {
                                await model.clearManualTarget()
                                editingTarget = false
                            }
                        }
                        .accessibilityIdentifier("clearManualTarget")
                        .disabled(model.isWorking)
                    }
                }
            }
            .navigationTitle("目標")
            .navigationBarTitleDisplayMode(.inline)
            .dismissesKeyboardOnTap()
            .keyboardDoneButton()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { editingTarget = false }
                }
                // **保存はツールバーに置く。** Form の下の方に置くと、
                // キーボードが出た時点で画面外に落ちて押せなくなる
                ToolbarItem(placement: .confirmationAction) {
                    Button(model.isWorking ? "保存中…" : "保存") {
                        Task {
                            await model.saveManualTarget()
                            if model.errorMessage == nil { editingTarget = false }
                        }
                    }
                    .disabled(model.isWorking)
                }
            }
        }
        // 伸ばせるようにする。キーボードが出ると medium では足りない
        .presentationDetents([.medium, .large])
    }

    // MARK: - 合計と残量

    /// **目標そのものをタップして直す。** 「目標を決める」ボタンを別に置くと、
    /// 数字を見て直したくなった場所と押す場所が離れる。
    @ViewBuilder
    private var summary: some View {
        Section {
            Button {
                editingTarget = true
            } label: {
                VStack(spacing: 8) {
                    // 1行目 —— 目標。ここが編集の入口
                    HStack(spacing: 6) {
                        Text(targetHeading)
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }

                    HStack {
                        Goal(label: "カロリー", value: model.target.map { Int($0.kcal) }, unit: "")
                        Divider()
                        Goal(label: "P", value: model.target.map { Int($0.proteinG) }, unit: "g")
                        Divider()
                        Goal(label: "F", value: model.target.map { Int($0.fatG) }, unit: "g")
                        Divider()
                        Goal(label: "C", value: model.target.map { Int($0.carbG) }, unit: "g")
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // **見出しは状態で変わる**（目標 / 目標（手動） / 目標（自動計算））。
            // 文言で引くとテストが状態に依存する
            .accessibilityIdentifier("openTarget")

            // **目標が出せなくても記録はできる。** 理由だけ見せる
            if let message = model.targetsMessage {
                Text(message).font(.caption).foregroundStyle(.orange)
            }
        }

        Section {
            HStack {
                Total(id: "mealTotalKcal", label: "カロリー",
                      value: model.totals.kcal, remaining: model.remaining?.kcal)
                Divider()
                Total(id: "mealTotalP", label: "P", value: Int(model.totals.proteinG),
                      remaining: model.remaining.map { Int($0.proteinG) })
                Divider()
                Total(id: "mealTotalF", label: "F", value: Int(model.totals.fatG),
                      remaining: model.remaining.map { Int($0.fatG) })
                Divider()
                Total(id: "mealTotalC", label: "C", value: Int(model.totals.carbG),
                      remaining: model.remaining.map { Int($0.carbG) })
            }
            // **読むだけの行。** ここを叩いたらキーボードを閉じる（#229）。
            // 見出しの文字だけでは細すぎて当たらなかった（実機で出た）
            .dismissesKeyboardWhenTapped()

            if model.totals.withoutMacros > 0 {
                Text("PFC 未入力が \(model.totals.withoutMacros) 件。合計はその分少ない")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text(model.remaining == nil ? "今日の合計" : "今日の残り / 合計")
                .dismissesKeyboardWhenTapped()
        }
    }

    /// **未設定のときも「目標」だけ。** `›` が押せることを示していて、
    /// 値が「—」なら未設定だと見れば分かる
    private var targetHeading: String {
        guard model.target != nil else { return "目標" }

        return model.targetIsManual ? "目標（手動）" : "目標（自動計算）"
    }

    // MARK: - 入力

    /// **PFC を先頭に置く。** 入力の主目的がこれで、名前と量は後回しでよい（#188）。
    @ViewBuilder
    private var input: some View {
        Section {
            HStack(spacing: 12) {
                Num(label: "P", text: $model.draft.proteinG).focused($focus, equals: .protein)
                    .accessibilityIdentifier("draftP")
                Num(label: "F", text: $model.draft.fatG).focused($focus, equals: .fat)
                    .accessibilityIdentifier("draftF")
                Num(label: "C", text: $model.draft.carbG).focused($focus, equals: .carb)
                    .accessibilityIdentifier("draftC")
            }

            // 打ちながら見える。**送らない** —— サーバが同じ式で計算する
            LabeledContent("カロリー") {
                Text(model.draft.kcal.map { "\($0) kcal" } ?? "— kcal")
                    .monospacedDigit()
                    .foregroundStyle(model.draft.kcal == nil ? .tertiary : .primary)
            }

            // **任意。** PFC を打つのが主目的なので後ろに置くが、
            // 打っている流れで名前を入れたいときに手が止まるので戻した（#230）
            LabeledContent("食べたもの") {
                TextField("任意", text: $model.draft.name)
                    .multilineTextAlignment(.trailing)
                    .focused($focus, equals: .draftName)
                    .accessibilityIdentifier("draftName")
            }

            // **PFC の下、記録の上。** 選ぶ → 確認 → 記録 の順で下に進む。
            // **ここは1行だけ。** 行を増やすと記録ボタンがキーボードの下に落ちる（#202）
            Button {
                focus = nil
                showingFoodList = true
            } label: {
                HStack {
                    Text("マスタから選ぶ")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption).foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("pickFromMaster")

            Button {
                focus = nil
                Task { await model.record() }
            } label: {
                Text(model.isWorking ? "記録中…" : "記録")
                    .bold().frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.draft.isEmpty || model.isWorking)
            .accessibilityIdentifier("recordButton")

            // **消したあとだけ出る。** 常時1行増えるわけではない。
            // 確認を挟むより、押してから戻せる方が速い
            if model.canUndoReset {
                Button("リセットを取り消す") { model.undoResetDraft() }
                    .font(.callout)
                    .accessibilityIdentifier("undoReset")
            }

            // **推定の根拠を出す。** 鵜呑みを防ぐ。出るのは推定した直後だけなので
            // 常時 1 行増えるわけではない
            if let note = model.estimateNote {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }

            // **編集中のエラーはここに出さない。** 直しているのは下の行なのに、
            // 上の「記録する」に赤字が出ると、どこで何が起きたか分からない
            if model.editingID == nil, let e = model.errorMessage {
                ErrorNote(e)
            }
        } header: {
            Text("記録する")
        }

        // 「量（1個 / 200g）」は入力に出さない。**PFC を打つのが主目的**で、
        // 量は思い出せないことも多い。後から足したければ行をタップして直せる。
        // 「食べたもの」は #230 で任意欄として戻した（外しすぎだった）。
        //
        // 過去の記録から選ぶ（N-02）もここに付いていたので、いまは使えない。
        // 引数つきの食品マスタ（#201）で作り直す
    }

    // MARK: - 今日の記録

    @ViewBuilder
    private var recorded: some View {
        if !model.meals.isEmpty {
            Section("今日の記録") {
                ForEach(model.meals) { meal in
                    if model.editingID == meal.id {
                        editor
                    } else {
                        row(meal)
                            .contentShape(Rectangle())
                            // **その場で開く。** 別画面に飛ばすと、直すたびに
                            // 行き来することになる
                            .onTapGesture { model.beginEditing(meal) }
                            .swipeActions {
                                Button("削除", role: .destructive) {
                                    Task { await model.delete(meal) }
                                }
                            }
                    }
                }
            }
        }
    }

    private func row(_ meal: Meal) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                // **時刻を先頭に。** 区分より「何時に食べたか」の方が
                // 思い出しやすく、並び順とも一致する
                Text(meal.at ?? "--:--")
                    .font(.subheadline).monospacedDigit()
                    .foregroundStyle(meal.at == nil ? .tertiary : .secondary)

                // **PFC を一覧に出す。** 何を食べたかより、
                // 何を摂ったかを見返すことの方が多い（#188）
                Macro(label: "P", value: meal.proteinG)
                Macro(label: "F", value: meal.fatG)
                Macro(label: "C", value: meal.carbG)

                Spacer()
                // **単位を書く。** 数字だけだと、隣の PFC のグラム数と
                // 見分けが付かない
                if let kcal = meal.kcal {
                    HStack(spacing: 2) {
                        Text("\(kcal)").monospacedDigit().font(.subheadline)
                        Text("kcal").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }

            // 名前は任意。入っていれば2行目に出す
            if let name = meal.name {
                Text(meal.qty.map { "\(name) / \($0)" } ?? name)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// 行を開いたときの編集欄（#193）。
    ///
    /// **Form の行として出す。** VStack に TextField を並べると、
    /// 周りの行と余白も区切り線も揃わず、開いた場所だけ浮いて見える。
    @ViewBuilder
    private var editor: some View {
        // **文字で打たせない。** "19:40" の形を人に守らせる理由が無い。
        // ホイールなら不正な値が入らず、検証も要らなくなる
        DatePicker(
            "時刻", selection: editTime, displayedComponents: .hourAndMinute
        )

        HStack(spacing: 12) {
            Num(label: "P", text: $model.editDraft.proteinG).focused($focus, equals: .editP)
            Num(label: "F", text: $model.editDraft.fatG).focused($focus, equals: .editF)
            Num(label: "C", text: $model.editDraft.carbG).focused($focus, equals: .editC)
        }

        LabeledContent("カロリー") {
            Text(model.editDraft.kcal.map { "\($0) kcal" } ?? "— kcal")
                .monospacedDigit()
                .foregroundStyle(model.editDraft.kcal == nil ? .tertiary : .primary)
        }

        LabeledContent("食べたもの") {
            TextField("任意", text: $model.editDraft.name)
                .multilineTextAlignment(.trailing)
                .focused($focus, equals: .editName)
        }

        LabeledContent("量") {
            TextField("1個 / 200g", text: $model.editDraft.qty)
                .multilineTextAlignment(.trailing)
                .focused($focus, equals: .editQty)
        }

        // **直している行のすぐ下に出す。** どこで失敗したかが分かる
        if let e = model.errorMessage {
            ErrorNote(e)
        }

        HStack {
            Button("やめる", role: .cancel) { model.cancelEditing() }
                .buttonStyle(.bordered)
            Spacer()
            Button(model.isWorking ? "保存中…" : "保存") {
                focus = nil
                Task { await model.saveEdit() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isWorking)
        }
    }
}

/// エラーの出し方を1か所に揃える。
///
/// **記号を付ける。** 赤字だけだと、色が読み取れない環境で
/// ただの注記と区別が付かない
struct ErrorNote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(.red)
    }
}

/// 一覧に出す PFC。**未入力は「—」**で、0 と区別する
private struct Macro: View {
    let label: String
    let value: Double?

    var body: some View {
        HStack(spacing: 1) {
            Text(label).font(.caption2).foregroundStyle(.tertiary)
            Text(value.map { ($0 == $0.rounded() ? String(Int($0)) : String($0)) + "g" } ?? "—")
                .font(.caption).monospacedDigit()
                .foregroundStyle(value == nil ? .tertiary : .secondary)
        }
    }
}

/// 目標の1項目。**未設定は「—」**で、0 と区別する
private struct Goal: View {
    let label: String
    let value: Int?
    let unit: String

    var body: some View {
        VStack(spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(.tertiary)
            Text(value.map { "\($0)\(unit)" } ?? "—")
                .font(.subheadline).monospacedDigit()
                .foregroundStyle(value == nil ? .tertiary : .secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct Total: View {
    /// 大きい方の数字に付ける。**UI テストから引くのはこれ1つ**（#334）
    let id: String
    let label: String
    let value: Int
    let remaining: Int?

    var body: some View {
        VStack(spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(.secondary)

            if let r = remaining {
                // **大きく出すのは残り。** 「あと何を食べるか」を決めるのに
                // 合計は要らない。超えたぶんは正の数で出して色で分ける
                HStack(spacing: 1) {
                    Text(r >= 0 ? "残" : "超").font(.caption2)
                    Text("\(abs(r))").font(.headline).monospacedDigit()
                        .accessibilityIdentifier(id)
                }
                .foregroundStyle(r >= 0 ? Color.primary : Color.orange)

                Text("計 \(value)")
                    .font(.caption2).foregroundStyle(.tertiary).monospacedDigit()
            } else {
                // 目標が無ければ残りを出せない。今までどおり合計だけ
                Text("\(value)").font(.headline).monospacedDigit()
                    .accessibilityIdentifier(id)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// マスタに登録する／登録済みを直す（要件 N-02 / ADR-0017）。
///
/// **いまの記録の入力とは別。** 開いたときに写すだけで、書き換えても
/// 記録側には影響しない。登録と編集で同じ画面を使い、違いは送り先だけ（#211）。
///
/// **`MealView` の computed property にしない。**
/// `navigationDestination` のクロージャで評価されると `MealView.body` の
/// 観測スコープの外になり、`model.foodComponents` を足しても再描画されない
/// （#217 で「引数を足すが効かない」として出た）。
/// **独立した `View` にすれば自分の `body` が観測スコープになる。**
/// 登録画面の入力欄。**引数は増えるので index を持つ**（#226）
private enum EditorField: Hashable {
    case name
    case totalP, totalF, totalC
    case compName(Int), compAmount(Int)
    case compP(Int), compF(Int), compC(Int)
}

private struct FoodEditorScreen: View {
    /// `@Bindable` にすると `$model.foodDraft.qty` のような束縛が取れる
    @Bindable var model: MealModel
    @Binding var name: String
    /// 保存が終わって画面を畳むとき
    let done: () -> Void

    @FocusState private var focus: EditorField?

    /// 入力欄の並び。**引数が増えると伸びる**ので毎回組み立てる（#226）
    private var fieldOrder: [EditorField] {
        var out: [EditorField] = [.name, .totalP, .totalF, .totalC]
        for (i, c) in model.foodComponents.enumerated() {
            // **出していない欄を並びに入れない。** 「次へ」で飛べない場所に
            // 進もうとしてキーボードが固まる（#345）。
            // 「全部」は名前を聞かず、単位は押して選ぶ形にした
            if !c.coversAll {
                out.append(.compName(i))
            }
            out.append(.compAmount(i))
            if !c.coversAll {
                out += [.compP(i), .compF(i), .compC(i)]
            }
        }

        return out
    }

    var body: some View {
        Form {
            Section {
                TextField("名前", text: $name)
                    .accessibilityIdentifier("foodName")
                    .focused($focus, equals: .name)
            }

            Section {
                HStack(spacing: 12) {
                    Num(label: "P", text: $model.foodDraft.proteinG)
                        .focused($focus, equals: .totalP)
                    Num(label: "F", text: $model.foodDraft.fatG)
                        .focused($focus, equals: .totalF)
                    Num(label: "C", text: $model.foodDraft.carbG)
                        .focused($focus, equals: .totalC)
                }
                LabeledContent("カロリー") {
                    Text(model.foodDraft.kcal.map { "\($0) kcal" } ?? "— kcal")
                        .monospacedDigit()
                        .foregroundStyle(model.foodDraft.kcal == nil ? .tertiary : .primary)
                }
            } header: {
                Text("PFC（合計）")
            } footer: {
                // **引数は合計のうちの一部**（#224）
                Text("食べたもの全体の値。一部だけ量が変わるなら下で引数を足す")
            }

            // **引数は詳細。** 既定は無しで、量が変わるものだけ足す（ADR-0017）
            Section {
                ForEach(Array($model.foodComponents.enumerated()), id: \.element.id) { i, $c in
                    VStack(spacing: 8) {
                        componentEditor($c, at: i)

                        // **全部＝合計そのもの。** 入れると引数は1つになる（#224）
                        Toggle("全部", isOn: Binding(
                            get: { c.coversAll },
                            set: { model.setCoversAll($0, at: i) }
                        ))
                        .font(.caption)
                        .accessibilityIdentifier("coversAll")
                    }
                }
                .onDelete { model.foodComponents.remove(atOffsets: $0) }

                Button {
                    model.addFoodComponent()
                } label: {
                    Label("引数を足す", systemImage: "plus")
                }
                .accessibilityIdentifier("addFoodComponent")
            } header: {
                Text("引数（任意）")
            } footer: {
                // **合計のうち一部を任せる**（#224）
                Text("「鶏むね 200g ぶんは P46」の形。上の合計のうち、この分だけが量で動く。"
                    + "全部が1つの量で決まるなら「全部」を入れる")
            }

            if let e = model.errorMessage {
                ErrorNote(e)
            }
        }
        .navigationTitle(model.editingFoodID == nil ? "マスタに登録" : "登録した内容を直す")
        .navigationBarTitleDisplayMode(.inline)
        .dismissesKeyboardOnTap()
        // **「次へ」で欄を移れるようにする**（#226）。
        // 下の方の欄はキーボードに隠れて押せないので、閉じずに移れる道が要る。
        // `keyboardDoneButton` と併用しない —— ツールバーが2つ出る
        .keyboardFocusBar(focus: $focus, order: fieldOrder)
        // **「やめる」は置かない。** push したので戻るボタンがその役目になる。
        // .cancellationAction を足すと戻るボタンが消える
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(model.editingFoodID == nil ? "登録" : "保存") {
                    Task {
                        await model.saveFood(name: name)
                        if model.errorMessage == nil { done() }
                    }
                }
                .disabled(model.isWorking)
                .accessibilityIdentifier("saveFood")
            }
        }
    }

    /// 引数1つの編集。
    private func componentEditor(_ c: Binding<FoodComponentDraft>, at i: Int) -> some View {
        VStack(spacing: 8) {
            // **「全部」は名前を聞かない**（#345）。合計そのものを表すので、
            // 「鶏むね」のような名前を付ける意味が無い
            if !c.coversAll.wrappedValue {
                TextField("名前（鶏ひき肉 / 砂糖）", text: c.name)
                    .accessibilityIdentifier("componentName")
                    .focused($focus, equals: .compName(i))
            }

            // **量は1つだけ**（#224）。「あたり」と「いつもの量」を持つと
            // 区別がつかないと言われたので統合した。
            //
            // **単位は量の隣に置く**（#345）。名前の横に離して置いていたら、
            // 量の欄が2つあるように見えると言われた
            HStack(spacing: 6) {
                Field(text: c.amount, width: 56, placeholder: "200")
                    .accessibilityIdentifier("componentAmountInput")
                    .focused($focus, equals: .compAmount(i))
                UnitPicker(unit: c.unit)
                Text("ぶんの PFC")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
            }

            // **「全部」なら PFC は合計と同じ。** 入れる意味が無いので隠す
            if !c.coversAll.wrappedValue {
                HStack(spacing: 12) {
                    Num(label: "P", text: c.proteinG).focused($focus, equals: .compP(i))
                    Num(label: "F", text: c.fatG).focused($focus, equals: .compF(i))
                    Num(label: "C", text: c.carbG).focused($focus, equals: .compC(i))
                }
            }
        }
        .padding(.vertical, 4)
    }
}


/// 単位の選択（#345）。
///
/// **枠だけの入力欄にしない。** `g` が入った四角を置いていたら、
/// 「これは何」と2回聞かれた。押すと選べると分かる形にする。
/// ただし**背景も色も足さない**。Form の行の中で浮く。
///
/// 自由入力も残す。「枚」「本」「カップ」まで並べると選ぶのが遅くなる
private struct UnitPicker: View {
    @Binding var unit: String
    @State private var editing = false
    @State private var typed = ""

    /// よく使うものだけ。**多すぎると探す時間の方が長くなる**
    private static let common = ["g", "ml", "個", "杯"]

    var body: some View {
        Menu {
            ForEach(Self.common, id: \.self) { u in
                Button(u) { unit = u }
            }
            Button("その他…") {
                typed = unit
                editing = true
            }
        } label: {
            // **色も背景も足さない。** 四角で囲うと入力欄に見え、
            // 色を変えると Form の行の中で浮く。矢印だけで足りる
            HStack(spacing: 2) {
                Text(unit.isEmpty ? "g" : unit)
                Image(systemName: "chevron.down").font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
        }
        .accessibilityIdentifier("componentUnit")
        .alert("単位", isPresented: $editing) {
            TextField("枚 / 本 / カップ", text: $typed)
            Button("やめる", role: .cancel) {}
            Button("使う") {
                let t = typed.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty { unit = t }
            }
        }
    }
}

/// 文章の中に置く小さな入力欄。**ラベルを持たない**（前後の文が説明する）
private struct Field: View {
    @Binding var text: String
    let width: CGFloat
    let placeholder: String

    var body: some View {
        TextField(placeholder, text: $text)
            .keyboardType(.decimalPad)
            .multilineTextAlignment(.center)
            .textFieldStyle(.roundedBorder)
            .frame(width: width)
    }
}

private struct Num: View {
    let label: String
    @Binding var text: String

    var body: some View {
        VStack(spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            TextField("", text: $text)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.center)
                .textFieldStyle(.roundedBorder)
        }
    }
}
