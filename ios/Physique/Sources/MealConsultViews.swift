import SwiftUI

/// 残りの PFC からの相談（要件 N-09）。
///
/// **返事は 1〜2 分かかる。** 送ったら閉じてよく、届いたら通知が来る。
/// 判断は MealConsultModel 側にあり、そちらはテストがある。
struct MealConsultSheet: View {
    @State private var model: MealConsultModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var typing: Bool

    init(api: APIClient, date: String, location: LocationSource, search: PlaceSearch) {
        _model = State(initialValue: MealConsultModel(api: api, date: date, location: location, search: search))
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if let consult = model.consult {
                            ForEach(consult.messages) { m in
                                ConsultMessageView(message: m).id(m.id)
                            }
                            status(consult).id("status")
                        } else {
                            intro
                        }
                        if let error = model.errorMessage {
                            Text(error).font(.caption).foregroundStyle(.red)
                        }
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: model.consult?.messages.count) {
                    withAnimation { proxy.scrollTo("status", anchor: .bottom) }
                }
            }
            // **入力欄は下に固定する。** キーボードが出ても送るボタンが隠れない（#202）
            .safeAreaInset(edge: .bottom) { composer }
            .navigationTitle("おすすめを相談")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { dismiss() }
                }
                if model.consult != nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            model.startNew()
                        } label: {
                            Image(systemName: "square.and.pencil")
                        }
                        .accessibilityLabel("新しい相談")
                        .accessibilityIdentifier("newConsult")
                    }
                }
            }
            .task {
                // 並べて走らせる。店を探している間は最初の送信を待たせる
                async let places: Void = model.lookUpPlaces()
                await model.load()
                await places
            }
            .task(id: model.consult?.status) { await model.pollWhileThinking() }
        }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("今日の残りの PFC から、近くのコンビニやチェーンで買えるものを提案します。手持ちのプロテインなどで埋められるなら、それも組み合わせます。")
                .font(.subheadline).foregroundStyle(.secondary)
            if model.lookingUpPlaces {
                Text("近くの店を探しています…").font(.caption).foregroundStyle(.secondary)
            } else if !model.places.isEmpty {
                Text("近くの店: " + model.places.prefix(3).joined(separator: "、"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            // 書き出しに迷わないように。押すと入力欄に入るだけで、送らない
            HStack {
                ForEach(["夜ご飯どうしよう", "コンビニで済ませたい"], id: \.self) { text in
                    Button(text) {
                        model.message = text
                        typing = true
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)
                }
            }
        }
    }

    @ViewBuilder
    private func status(_ consult: MealConsult) -> some View {
        if consult.status.isThinking {
            HStack(spacing: 8) {
                ProgressView()
                Text("考えています（1〜2 分。閉じても届いたら通知が来ます）")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("consultThinking")
        } else if consult.status == .failed {
            Text("返事を作れなかった。もう一度送ってください")
                .font(.caption).foregroundStyle(.orange)
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("店の名前や好みも書けます", text: $model.message, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .focused($typing)
                .accessibilityIdentifier("consultInput")
            Button {
                Task { await model.send() }
            } label: {
                Image(systemName: "arrow.up.circle.fill").font(.title)
            }
            .disabled(!model.canSend)
            .accessibilityLabel("送る")
            .accessibilityIdentifier("sendConsult")
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

private struct ConsultMessageView: View {
    let message: MealConsultMessage

    var body: some View {
        if message.role == .user {
            VStack(alignment: .trailing, spacing: 4) {
                Text(message.body)
                    .padding(10)
                    .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
                if let r = message.remaining {
                    Text("送った時点の残り \(macros(r))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(message.body)
                ForEach(Array((message.suggestions ?? []).enumerated()), id: \.offset) { _, s in
                    ConsultSuggestionCard(suggestion: s)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct ConsultSuggestionCard: View {
    let suggestion: ConsultSuggestion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(suggestion.title).font(.subheadline.bold())
            if let place = suggestion.place {
                Text(place).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Array(suggestion.items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline) {
                    Text(item.source.label)
                        .font(.caption2)
                        .padding(.horizontal, 4)
                        .background(badge(item.source), in: Capsule())
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name + (item.qty.map { "（\($0)）" } ?? "")).font(.caption)
                        Text(itemMacros(item)).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            Divider()
            Text("合計 \(macros(suggestion.total))").font(.caption.bold())
            if let note = suggestion.note {
                Text(note).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    private func badge(_ source: ConsultSource) -> Color {
        switch source {
        case .chain: .blue.opacity(0.2)
        case .own: .green.opacity(0.2)
        case .other, .unknown: .gray.opacity(0.2)
        }
    }

    private func itemMacros(_ i: ConsultSuggestionItem) -> String {
        [("", i.kcal, "kcal"), ("P ", i.proteinG, "g"), ("F ", i.fatG, "g"), ("C ", i.carbG, "g")]
            .compactMap { label, v, unit in v.map { "\(label)\(number($0))\(unit)" } }
            .joined(separator: " / ")
    }
}

private func macros(_ m: ConsultMacros) -> String {
    "\(number(m.kcal))kcal / P \(number(m.proteinG)) / F \(number(m.fatG)) / C \(number(m.carbG))"
}

/// 整数なら小数を出さない
private func number(_ v: Double) -> String {
    v.rounded() == v ? String(Int(v)) : String(format: "%.1f", v)
}
