import PhotosUI
import SwiftUI

// 食事の写真をエージェントに渡す画面（要件 N-06 / ADR-0019）。
// 判断は MealAgentDraftModel.swift にあり、そちらはテストがある。

// MARK: - 撮って送る

/// 写真を撮って（選んで）、一言を添えて送る。**送ったら閉じる。**
///
/// 推定は約1分かかるので、ここでは待たない。結果は確認待ちの一覧に出る。
struct MealDraftComposeSheet: View {
    @State private var composer: MealDraftComposer
    private let onSent: (MealAgentDraft) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var capturing = false
    @State private var picked: [PhotosPickerItem] = []

    init(
        api: APIClient, location: LocationSource, search: PlaceSearch,
        onSent: @escaping (MealAgentDraft) -> Void
    ) {
        _composer = State(initialValue: MealDraftComposer(api: api, location: location, search: search))
        self.onSent = onSent
    }

    var body: some View {
        NavigationStack {
            Form {
                photosSection
                noteSection
                placesSection

                if let e = composer.errorMessage {
                    Section { ErrorNote(e) }
                }
            }
            .navigationTitle("食事を撮る")
            .navigationBarTitleDisplayMode(.inline)
            .keyboardDoneButton()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("やめる") { dismiss() }
                        .disabled(composer.isSending)
                }
                // **送るはツールバーに置く。** 一言を打っている最中も押せる。
                // Form の下に置くとキーボードの下に落ちる（#202 と同じ事故）
                ToolbarItem(placement: .confirmationAction) {
                    if composer.isSending {
                        ProgressView()
                    } else {
                        Button("送る") { send() }
                            .bold()
                            .disabled(!composer.canSubmit)
                            .accessibilityIdentifier("sendMealDraft")
                    }
                }
            }
            .fullScreenCover(isPresented: $capturing) {
                CameraPicker { data in
                    capturing = false
                    if let data { composer.add(data) }
                }
                .ignoresSafeArea()
            }
            .onChange(of: picked) { _, items in
                guard !items.isEmpty else { return }
                Task {
                    for item in items {
                        // **元のデータのまま受け取る。** EXIF の撮影日時を読むため。
                        // JPEG に直すのは送る直前（composer.submit）
                        if let data = try? await item.loadTransferable(type: Data.self) {
                            composer.add(data)
                        }
                    }
                    picked = []
                }
            }
        }
        .interactiveDismissDisabled(composer.isSending)
        // **カメラは自動で開かない。** 撮ってある写真を選ぶことも多い（利用者の判断、2026-11-28）
        .task { composer.startLookingUpPlaces() }
    }

    private var photosSection: some View {
        Section {
            if !composer.photos.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(Array(composer.photos.enumerated()), id: \.offset) { i, data in
                            Thumbnail(data: data) { composer.removePhoto(at: i) }
                        }
                    }
                }
                .accessibilityIdentifier("draftPhotos")
            }

            if cameraIsAvailable {
                Button {
                    capturing = true
                } label: {
                    Label(composer.photos.isEmpty ? "撮る" : "もう1枚撮る", systemImage: "camera")
                }
                .disabled(composer.remainingPhotos == 0)
                .accessibilityIdentifier("draftCamera")
            }

            PhotosPicker(
                selection: $picked,
                maxSelectionCount: max(1, composer.remainingPhotos),
                matching: .images
            ) {
                Label("ライブラリから選ぶ", systemImage: "photo.on.rectangle")
            }
            .disabled(composer.remainingPhotos == 0)
            .accessibilityIdentifier("draftLibrary")

            #if DEBUG
            // **UI テスト専用。** カメラもライブラリもシステムの UI で、テストから操作できない
            if UITestSupport.isActive {
                Button("テスト用の写真") { composer.add(UITestSupport.samplePhoto) }
                    .accessibilityIdentifier("draftStubPhoto")
            }
            #endif
        } header: {
            Text("写真（\(composer.photos.count)/\(MealDraftComposer.maxPhotos)）")
        } footer: {
            Text("料理・食べ終わり・レシート・成分表示。何を撮ってもよい")
        }
    }

    private var noteSection: some View {
        Section {
            TextField("大盛り、半分残した", text: $composer.note, axis: .vertical)
                .lineLimit(1...4)
                .accessibilityIdentifier("draftNote")
        } header: {
            // 写真があれば任意、無ければこれだけで送る（#402）
            Text("一言")
        } footer: {
            // 音声はキーボードのマイクで足りる（ADR-0019）。自前の録音は持たない
            Text("写真なしでも、文章だけで送れる（例: 吉野家のチゲ鍋定食）。"
                 + "オプションや量は写真に写らない。キーボードのマイクで話してもよい")
        }
    }

    @ViewBuilder
    private var placesSection: some View {
        Section {
            if composer.lookingUpPlaces {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("近くの店を探している").foregroundStyle(.secondary)
                }
            } else if !composer.places.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    // どこを基準に引いたかを出す。後から送るときに「今いる場所」と取り違えない
                    Text(composer.placesFromPhoto ? "写真を撮った場所の近く" : "今いる場所の近く")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(composer.places.prefix(3).joined(separator: "、")
                         + (composer.places.count > 3 ? " 他" : ""))
                        .font(.subheadline)
                        .accessibilityIdentifier("draftPlaces")
                }
            } else if composer.canOfferPlaces {
                Button {
                    Task { await composer.enablePlaces() }
                } label: {
                    Label("近くの店を候補にする", systemImage: "mappin.and.ellipse")
                }
                .accessibilityIdentifier("enableDraftPlaces")
            } else {
                Text("候補なし").foregroundStyle(.secondary)
            }
        } header: {
            Text("店の候補")
        } footer: {
            Text("送るのは店の名前だけ。いる場所は送らない")
        }
    }

    private func send() {
        Task {
            guard let draft = await composer.submit() else { return }
            onSent(draft)
            dismiss()
        }
    }
}

/// 撮った写真の小さな見本。**外せる**（撮り直しのため）
private struct Thumbnail: View {
    let data: Data
    let onRemove: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Color.secondary.opacity(0.2)
                }
            }
            .frame(width: 72, height: 72)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.6))
            }
            .buttonStyle(.plain)
            .padding(2)
        }
    }
}

// MARK: - 確認待ちの一覧

/// 確認待ちの下書き。**提案を開いて確定するか、文章で直す。**
struct MealDraftListSheet: View {
    let api: APIClient
    @Bindable var drafts: MealDraftsModel
    /// 記録した食事を渡す。呼ぶ側が記録した日を開いて取り直す
    let onConfirmed: ([Meal]) -> Void
    /// 推定に失敗したものを手入力に回す
    let onManual: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var path: [UUID] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if let e = drafts.errorMessage {
                    ErrorNote(e)
                }

                if drafts.drafts.isEmpty {
                    Text("確認待ちは無い。写真を送ると、1分ほどでここに提案が出る")
                        .font(.caption).foregroundStyle(.secondary)
                }

                ForEach(drafts.drafts) { d in
                    NavigationLink(value: d.id) {
                        MealDraftRow(draft: d)
                    }
                    .accessibilityIdentifier("mealDraftRow.\(d.status.rawValue)")
                }
            }
            .navigationTitle("確認待ち")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await drafts.refresh() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
            .navigationDestination(for: UUID.self) { id in
                if let d = drafts.drafts.first(where: { $0.id == id }) {
                    MealDraftDetailView(
                        api: api, draft: d,
                        onUpdate: { drafts.didUpdate($0) },
                        onClose: { confirmed in
                            drafts.didClose(id)
                            path.removeAll()
                            if !confirmed.isEmpty { onConfirmed(confirmed) }
                        },
                        onManual: {
                            drafts.didClose(id)
                            onManual()
                        }
                    )
                }
            }
        }
        .task { await drafts.refresh() }
    }
}

private struct MealDraftRow: View {
    let draft: MealAgentDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                StatusBadge(status: draft.status)
                Text(JST.displayString(from: draft.date) + (draft.at.map { " \($0)" } ?? ""))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Text(title).font(.subheadline).lineLimit(2)
            if let kcal = totalKcal {
                Text("\(kcal) kcal").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }

    private var title: String {
        if let p = draft.proposal, !p.items.isEmpty {
            let names = p.items.map(\.name).joined(separator: "・")

            return p.place.map { "\($0)：\(names)" } ?? names
        }
        if draft.status == .failed { return draft.error ?? "推定できなかった" }

        // 一言だけで送ったもの（#402）に「写真 0 枚」と出さない
        return draft.photos.isEmpty ? "写真なし" : "写真 \(draft.photos.count) 枚"
    }

    private var totalKcal: Int? {
        guard draft.status == .proposed, let items = draft.proposal?.items else { return nil }
        let values = items.compactMap(\.kcal)

        return values.isEmpty ? nil : values.reduce(0, +)
    }
}

private struct StatusBadge: View {
    let status: MealDraftStatus

    var body: some View {
        Text(label)
            .font(.caption2.bold())
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }

    private var label: String {
        switch status {
        case .pending, .running: "推定中"
        case .proposed: "確認待ち"
        case .failed: "失敗"
        case .confirmed: "記録済み"
        case .discarded: "破棄"
        case .unknown: "不明"
        }
    }

    private var color: Color {
        switch status {
        case .pending, .running: .blue
        case .proposed: .green
        case .failed: .red
        default: .secondary
        }
    }
}

// MARK: - 提案を確認する

/// 提案を確認して記録する。**数値は手で直せるし、文章でも直せる。**
struct MealDraftDetailView: View {
    @State private var model: MealDraftDetailModel
    private let onUpdate: (MealAgentDraft) -> Void
    /// 記録した食事を渡す。**破棄したときは空**
    private let onClose: ([Meal]) -> Void
    private let onManual: () -> Void
    @State private var confirmingDiscard = false

    init(
        api: APIClient, draft: MealAgentDraft,
        onUpdate: @escaping (MealAgentDraft) -> Void,
        onClose: @escaping ([Meal]) -> Void,
        onManual: @escaping () -> Void
    ) {
        _model = State(initialValue: MealDraftDetailModel(api: api, draft: draft))
        self.onUpdate = onUpdate
        self.onClose = onClose
        self.onManual = onManual
    }

    var body: some View {
        Form {
            if model.isEstimating {
                estimatingSection
            } else if model.draft.status == .failed {
                failedSection
            } else if model.draft.status == .unknown {
                Section { Text("この状態はアプリが知らない。アプリを更新する").foregroundStyle(.secondary) }
            }

            if !model.isEstimating, let p = model.draft.proposal {
                proposalSections(p)
            }

            messageSection

            if let e = model.errorMessage {
                Section { ErrorNote(e) }
            }

            Section {
                Button("破棄", role: .destructive) { confirmingDiscard = true }
                    .disabled(model.isWorking)
                    .accessibilityIdentifier("discardDraft")
            }
        }
        .navigationTitle(model.draft.proposal?.place ?? "提案")
        .navigationBarTitleDisplayMode(.inline)
        .keyboardDoneButton()
        .toolbar {
            // **記録するはツールバーに置く。** 数字を直している最中も押せる（#202）
            ToolbarItem(placement: .confirmationAction) {
                Button("記録する") {
                    Task { if await model.confirm() { onClose(model.confirmed) } }
                }
                .bold()
                .disabled(!model.canConfirm)
                .accessibilityIdentifier("confirmDraft")
            }
        }
        .confirmationDialog("この下書きを破棄する", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("破棄する", role: .destructive) {
                Task { if await model.discard() { onClose([]) } }
            }
            .accessibilityIdentifier("confirmDiscardDraft")
        }
        // 開いたら取り直す。**写真の署名付きURLは短期**なので、一覧のものは切れていることがある
        .task { await model.reload() }
        // **推定中だけ取り直す。** 状態が変わるたびに付け直し、画面を閉じたら止まる
        .task(id: model.draft.status) { await model.pollWhileEstimating() }
        .onChange(of: model.draft.updatedAt) { onUpdate(model.draft) }
    }

    private var estimatingSection: some View {
        Section {
            HStack(spacing: 12) {
                ProgressView()
                VStack(alignment: .leading, spacing: 2) {
                    Text("推定中")
                        // **スタックに付けても引けない。** Text に付ける（#319 と同じ）
                        .accessibilityIdentifier("draftEstimating")
                    Text("1分ほどかかる。閉じて待ってよい")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var failedSection: some View {
        Section {
            ErrorNote(model.draft.error ?? "推定できなかった")
            Button {
                Task {
                    if await model.discard() { onManual() }
                }
            } label: {
                Label("破棄して手入力する", systemImage: "keyboard")
            }
            .disabled(model.isWorking)
            .accessibilityIdentifier("draftManual")
        } footer: {
            Text("下の欄で補足を送ると、もう一度推定する")
        }
    }

    @ViewBuilder
    private func proposalSections(_ p: MealProposal) -> some View {
        // **質問は品目の上に出す。** 答えると値が変わるので、数字を直す前に見てほしい
        if !model.questions.isEmpty {
            questionsSection
        }

        Section {
            ForEach($model.items) { $item in
                ItemEditor(item: $item)
            }
            .onDelete { model.removeItems(at: $0) }
        } header: {
            HStack {
                Text("品目")
                Spacer()
                if let c = p.confidence { Text(c.label) }
            }
        } footer: {
            Text("数字は直してから記録できる。違う品目は左にスワイプして消す")
        }

        if !p.photos.isEmpty {
            Section("写真の読み取り") {
                ForEach(p.photos, id: \.position) { ph in
                    PhotoReading(reading: ph, photo: model.draft.photos.first { $0.position == ph.position })
                }
            }
        }

        Section("根拠") {
            Text(p.summary).font(.footnote)
            ForEach(p.sources ?? [], id: \.self) { s in
                if let url = URL(string: s) {
                    Link(s, destination: url).font(.caption).lineLimit(1)
                }
            }
        }
    }

    private var questionsSection: some View {
        Section {
            ForEach(Array(model.questions.enumerated()), id: \.offset) { i, q in
                VStack(alignment: .leading, spacing: 8) {
                    Text(q.text).font(.subheadline)
                    // 選択肢は横に流す。長い名前（「豆乳(調製豆乳)に変更」など）もあるので折り返す
                    ChoiceFlow(spacing: 6) {
                        ForEach(Array((q.choices ?? []).enumerated()), id: \.offset) { j, choice in
                            let selected = model.chosen(for: i) == choice
                            Button {
                                model.choose(choice, for: i)
                            } label: {
                                Text(choice).font(.footnote)
                            }
                            // **Form の行の中のボタンは、枠つきにしないと行全体が1つのボタンになる**
                            .buttonStyle(.bordered)
                            .tint(selected ? .accentColor : .secondary)
                            .accessibilityIdentifier("draftChoice.\(i).\(j)")
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                }
                .padding(.vertical, 2)
            }

            Button {
                Task { await model.sendAnswers() }
            } label: {
                Label("答えて推定し直す", systemImage: "arrow.clockwise")
            }
            .disabled(!model.canAnswer)
            .accessibilityIdentifier("sendAnswers")
        } header: {
            Text("確かめたいこと")
        } footer: {
            Text("答えなくても、今の値で記録できる。下の欄に一言を書くと一緒に送る")
        }
    }

    private var messageSection: some View {
        Section {
            // **送るボタンは欄の横に置く。** 欄にフォーカスすると Form がその行を
            // キーボードの上まで送るので、横にあれば隠れない
            HStack(alignment: .bottom) {
                TextField("並じゃなくて大盛り", text: $model.message, axis: .vertical)
                    .lineLimit(1...4)
                    .accessibilityIdentifier("draftMessage")
                Button {
                    Task { await model.sendMessage() }
                } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.title2)
                }
                .disabled(!model.canSendMessage)
                .accessibilityLabel("直してもらう")
                .accessibilityIdentifier("sendDraftMessage")
            }

            ForEach(Array(model.draft.messages.enumerated()), id: \.offset) { _, m in
                Text(m.body).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("文章で直す")
        } footer: {
            Text("送ると最初から推定し直す")
        }
    }
}

/// 1品の入力欄。**PFC を先頭寄りに並べる**（入力の主目的。#188）
private struct ItemEditor: View {
    @Binding var item: MealDraftItemForm

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("品目", text: $item.name)
                .font(.subheadline.bold())
                .accessibilityIdentifier("draftItemName")
            HStack(spacing: 8) {
                NumberBox(label: "kcal", text: $item.kcal, id: "draftItemKcal", keyboard: .numberPad)
                NumberBox(label: "P", text: $item.proteinG, id: "draftItemP")
                NumberBox(label: "F", text: $item.fatG, id: "draftItemF")
                NumberBox(label: "C", text: $item.carbG, id: "draftItemC")
            }
            TextField("量", text: $item.qty)
                .font(.caption)
            if !item.options.isEmpty {
                Text(item.options.joined(separator: "・"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct NumberBox: View {
    let label: String
    @Binding var text: String
    let id: String
    var keyboard: UIKeyboardType = .decimalPad

    var body: some View {
        VStack(spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            TextField("—", text: $text)
                .keyboardType(keyboard)
                .multilineTextAlignment(.center)
                .monospacedDigit()
                // **枠を付けて 44pt にする。** 細い数字だけだとタップが外れる（docs/04-development/swift/ui-layout.md）
                .frame(minHeight: 36)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityIdentifier(id)
        }
        .frame(maxWidth: .infinity)
    }
}

/// 写真1枚と、エージェントの読み取り。**外れていればその場で気付ける**（ADR-0019）
private struct PhotoReading: View {
    let reading: MealProposalPhoto
    let photo: MealDraftPhoto?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            AsyncImage(url: photo?.url) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Color.secondary.opacity(0.15)
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 2) {
                Text("\(reading.position + 1)枚目・\(reading.role.label)")
                    .font(.caption.bold())
                Text(reading.reading).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// 選択肢を横に並べ、入り切らなければ折り返す。
private struct ChoiceFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)

        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0,
                      height: rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for i in row.indices {
                let size = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = [Row()]
        for i in subviews.indices {
            let size = subviews[i].sizeThatFits(.unspecified)
            let needed = rows[rows.count - 1].indices.isEmpty ? size.width : rows[rows.count - 1].width + spacing + size.width
            if needed > width, !rows[rows.count - 1].indices.isEmpty {
                rows.append(Row())
            }
            var row = rows[rows.count - 1]
            row.width = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.indices.append(i)
            rows[rows.count - 1] = row
        }

        return rows
    }
}
